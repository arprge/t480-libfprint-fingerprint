#!/usr/bin/bash
set -euo pipefail

# Install patched libfprint + native fprintd + S3 suspend/resume fixes on Fedora, AerynOS, or Arch Linux.
# Run as a normal user (uses sudo for privileged steps) or as root (Fedora/AerynOS only).

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TOPDIR="${RPMBUILD_TOPDIR:-$ROOT_DIR/rpmbuild}"
STONE_TOPDIR="${STONEBUILD_TOPDIR:-$ROOT_DIR/stonebuild}"
ARCH_TOPDIR="${ARCHBUILD_TOPDIR:-$ROOT_DIR/archbuild}"

readonly VALIDITY_DATA_DIR="/usr/share/libfprint/validity"
readonly USB_VENDOR="06cb"
readonly USB_PRODUCT="009a"
readonly RUNTIME_DROPIN_DIR="/run/systemd/system/fprintd.service.d"
readonly RUNTIME_DROPIN="${RUNTIME_DROPIN_DIR}/99-allow-flash-writes.conf"

# AerynOS paths & identifiers
readonly AERYNOS_STATE_DIR="/var/lib/t480-libfprint"
readonly AERYNOS_REPO_DIR="${AERYNOS_STATE_DIR}/repo"
readonly AERYNOS_REPO_NAME="t480-libfprint"
readonly AERYNOS_REPO_PRIORITY="100"
readonly PAM_MANAGED_MARKER="# Managed by t480-libfprint-fingerprint"
readonly AERYNOS_RESUME_UNIT="/etc/systemd/system/fprintd-resume-reset.service"

# Arch Linux package identifiers
readonly ARCH_PKGNAME="libfprint-validity-t480"
readonly ARCH_DATA_PKGNAME="libfprint-validity-t480-data"

# shellcheck source=scripts/lib-aerynos.sh
source "$ROOT_DIR/scripts/lib-aerynos.sh"

# CLI option defaults
SKIP_BUILD=0
KEEP_BUILD=0
SKIP_VERSIONLOCK=0
SKIP_DATA=0
SKIP_WAKE_FIXES=0
WAKE_FIXES_ONLY=0
INSTALL_DEPS=0
INIT_SENSOR=0
DRY_RUN=0
ASSUME_YES=0

# Runtime state
DISTRO=""
DNF=""
DNF_IS_DNF5=0
FEDORA_VER="?"
AERYNOS_VER="?"
ARCH_NAME="Arch Linux"
HAS_SYSTEM_MODEL=0
CUR_LIBFPRINT="not installed"
DATA_READY=0
DATA_PKG_READY=0
PAM_READY=0
STEP=0
TOTAL_STEPS=0
FLASH_GATE_ACTIVE=0

C_RESET=""
C_BOLD=""
C_DIM=""
C_CYAN=""
C_GREEN=""
C_YELLOW=""
C_RED=""

init_colors() {
    # Respect NO_COLOR, dumb terminals, and non-TTY stdout.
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
ui_sub()  { printf "           %s%s%s\n" "${C_DIM}" "$1" "${C_RESET}"; }
ui_step() { printf "\n%s[%d/%d]%s %s%s%s\n" "${C_BOLD}${C_CYAN}" "$1" "$2" "${C_RESET}" "${C_BOLD}" "$3" "${C_RESET}"; }
ui_ok()   { printf "  %s[OK]%s   %s\n" "${C_GREEN}" "${C_RESET}" "$1"; }
ui_skip() { printf "  %s[SKIP]%s %s\n" "${C_DIM}" "${C_RESET}" "$1"; }
ui_warn() { printf "  %s[WARN]%s %s\n" "${C_YELLOW}" "${C_RESET}" "$1" >&2; }
ui_err()  { printf "  %s[ERR]%s  %s\n" "${C_RED}" "${C_RESET}" "$1" >&2; }

usage() {
    cat <<EOF
Usage: ${0##*/} [OPTIONS]

Supports Fedora (RPM/dnf), AerynOS (.stone/moss), and Arch Linux (PKGBUILD/pacman).

Options:
  --install-deps      Install build dependencies before building (Fedora: dnf builddep; AerynOS: boulder/curl/git/python3; Arch: base-devel/makepkg -s)
  --skip-build        Skip building packages (use already-built RPMs in rpmbuild/RPMS/, .stones in stonebuild/out/, or .pkg.tar.* in archbuild/out/)
  --keep-build        Keep local rpmbuild/, stonebuild/, or archbuild/ directory after installation
  --skip-data         Skip extracting/installing ${VALIDITY_DATA_DIR}/ blobs
  --no-wake-fixes     Skip installing S3 suspend/resume udev & systemd hooks
  --wake-fixes-only   Only install/update S3 wake fixes (skip package build/install & data)
  --init-sensor       Allow one-time flash write/pairing for a fresh, uninitialized sensor
  --no-versionlock    Do not pin libfprint with dnf versionlock (Fedora only)
  --dry-run           Print planned system changes and exit without modifying anything
  -y, --yes           Skip interactive confirmation prompt
  -h, --help          Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --skip-build)      SKIP_BUILD=1; shift ;;
            --keep-build)      KEEP_BUILD=1; shift ;;
            --install-deps)    INSTALL_DEPS=1; shift ;;
            --skip-data)       SKIP_DATA=1; shift ;;
            --no-wake-fixes)   SKIP_WAKE_FIXES=1; shift ;;
            --wake-fixes-only) WAKE_FIXES_ONLY=1; shift ;;
            --init-sensor)     INIT_SENSOR=1; shift ;;
            --no-versionlock)  SKIP_VERSIONLOCK=1; shift ;;
            --dry-run)         DRY_RUN=1; shift ;;
            -y|--yes)          ASSUME_YES=1; shift ;;
            -h|--help)         usage; exit 0 ;;
            *)
                ui_err "Unknown option: $1"
                usage >&2
                exit 1
                ;;
        esac
    done
}

validate_args() {
    if (( WAKE_FIXES_ONLY && SKIP_WAKE_FIXES )); then
        ui_err "--wake-fixes-only cannot be combined with --no-wake-fixes"
        exit 1
    fi
    if (( WAKE_FIXES_ONLY && (SKIP_BUILD || INSTALL_DEPS || SKIP_DATA || INIT_SENSOR || SKIP_VERSIONLOCK) )); then
        ui_err "--wake-fixes-only cannot be combined with build, package, data, or sensor-init options"
        exit 1
    fi
}

detect_distro() {
    local os_file="${T480_OS_RELEASE:-}"
    local os_id=""
    local os_id_like=""
    local ver_id=""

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
        ver_id="$(parse_os_release_field "$os_file" "VERSION_ID")"
    fi

    if [[ "$os_id" == "aerynos" || "$os_id" == "serpentos" || " $os_id_like " == *" aerynos "* || " $os_id_like " == *" serpentos "* ]]; then
        DISTRO="aerynos"
        [[ -n "$ver_id" ]] && AERYNOS_VER="$ver_id"
        return 0
    fi

    if [[ "$os_id" == "fedora" || " $os_id_like " == *" fedora "* ]]; then
        DISTRO="fedora"
        [[ -n "$ver_id" ]] && FEDORA_VER="$ver_id"
        return 0
    fi

    if [[ "$os_id" == "arch" || "$os_id" == "archarm" || "$os_id" == "cachyos" || "$os_id" == "endeavouros" || "$os_id" == "manjaro" || "$os_id" == "garuda" || " $os_id_like " == *" arch "* ]]; then
        DISTRO="arch"
        local pretty_name=""
        pretty_name="$(parse_os_release_field "$os_file" "NAME")"
        [[ -n "$pretty_name" ]] && ARCH_NAME="$pretty_name"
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
            ui_err "Neither dnf5 nor dnf was found. This path targets Fedora."
            exit 1
        fi
        if [[ "${DNF##*/}" == "dnf5" ]]; then
            DNF_IS_DNF5=1
        fi
    elif [[ "$DISTRO" == "arch" ]]; then
        if ! command -v pacman >/dev/null 2>&1; then
            ui_err "pacman was not found. This path targets Arch Linux."
            exit 1
        fi
        if (( ! WAKE_FIXES_ONLY && ! SKIP_BUILD && EUID == 0 )); then
            ui_err "On Arch Linux, run ${0##*/} as a normal user (makepkg refuses to run as root; sudo will be used for pacman)."
            exit 1
        fi
    else
        if ! command -v moss >/dev/null 2>&1; then
            ui_err "moss was not found. This path targets AerynOS."
            exit 1
        fi
    fi
}

pam_fingerprint_enabled() {
    if [[ "$DISTRO" == "fedora" ]]; then
        local out=""
        command -v authselect >/dev/null 2>&1 || return 1
        out="$(authselect current 2>/dev/null || true)"
        [[ "$out" == *"with-fingerprint"* ]]
        return $?
    fi

    [[ -f /etc/pam.d/sudo ]] && grep -q "pam_fprintd\.so" /etc/pam.d/sudo
}

validity_data_ready() {
    local target_dir="${1:-$VALIDITY_DATA_DIR}"
    if command -v python3 >/dev/null 2>&1 && [[ -f "$ROOT_DIR/scripts/extract-validity-data.py" ]]; then
        python3 "$ROOT_DIR/scripts/extract-validity-data.py" --verify --output "$target_dir" >/dev/null 2>&1
        return $?
    fi
    [[ -f "$target_dir/06cb_009a/init.bin" && -f "$target_dir/6_07f_lenovo_mis_qm.xpfwext" ]]
}

preflight_check() {
    detect_distro

    if [[ "$DISTRO" == "fedora" ]]; then
        local raw_ver=""
        if command -v rpm >/dev/null 2>&1; then
            raw_ver="$(rpm -E %fedora 2>/dev/null || true)"
            if [[ "$raw_ver" =~ ^[0-9]+$ ]]; then
                FEDORA_VER="$raw_ver"
            fi
            CUR_LIBFPRINT="$(rpm -q libfprint 2>/dev/null || printf '%s' "not installed")"
        fi
        if validity_data_ready "$VALIDITY_DATA_DIR"; then
            DATA_READY=1
        fi
    elif [[ "$DISTRO" == "arch" ]]; then
        if command -v pacman >/dev/null 2>&1; then
            CUR_LIBFPRINT="$(pacman -Q "$ARCH_PKGNAME" 2>/dev/null || pacman -Q libfprint 2>/dev/null || printf '%s' "not installed")"
            if pacman -Q "$ARCH_DATA_PKGNAME" >/dev/null 2>&1; then
                DATA_PKG_READY=1
            fi
        fi
        if validity_data_ready "$VALIDITY_DATA_DIR"; then
            DATA_READY=1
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
        if validity_data_ready "$VALIDITY_DATA_DIR"; then
            DATA_READY=1
            if compgen -G "$AERYNOS_REPO_DIR/libfprint-validity-data-*.stone" >/dev/null 2>&1; then
                DATA_PKG_READY=1
            fi
        fi
    fi

    if pam_fingerprint_enabled; then
        PAM_READY=1
    else
        PAM_READY=0
    fi
}

print_plan_fedora() {
    ui_header "t480-libfprint-fingerprint — Installer (Fedora ${FEDORA_VER})"
    printf "  %sTarget device:%s  Synaptics %s:%s (Metallica MIS)\n" \
        "${C_DIM}" "${C_RESET}" "$USB_VENDOR" "$USB_PRODUCT"
    printf "  %sCurrent pkg:%s    %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

    if (( WAKE_FIXES_ONLY )); then
        ui_plan "CLEAN"  "Remove any old or experimental udev/systemd wake overrides"
        ui_plan "WRITE"  "Install the 3 suspend/resume fixes:"
        ui_sub  "/etc/udev/rules.d/61-validity-no-persist.rules   (re-enumerate USB on wake)"
        ui_sub  "/usr/lib/systemd/system-sleep/fprintd-reset         (clear stale fprintd on wake)"
        ui_sub  "/etc/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
        ui_plan "RELOAD" "Reload systemd & udev, re-trigger ${USB_VENDOR}:${USB_PRODUCT}, and restart fprintd if running"
        return 0
    fi

    if (( ! SKIP_BUILD )); then
        ui_plan "BUILD" "Download Fedora's libfprint source and build a patched RPM"
        ui_sub  "Adds Validity ${USB_VENDOR}:${USB_PRODUCT} driver (MR !626), T480 fixes, and fast probe"
        if (( INSTALL_DEPS )); then
            ui_sub "Installs RPM build dependencies via dnf builddep first"
        fi
    else
        ui_plan "USE"   "Use already-built RPM from ${TOPDIR}/RPMS/"
    fi

    ui_plan "PKG"   "Install patched libfprint + stock fprintd & fprintd-pam via dnf"

    if (( ! SKIP_WAKE_FIXES )); then
        if (( ! SKIP_BUILD )); then
            ui_plan "RPM"  "Bundle S3 suspend/resume fixes inside the RPM (owned by dnf):"
        else
            ui_plan "WAKE" "Ensure S3 suspend/resume fixes are active (via RPM or /etc/)"
        fi
        ui_sub  "/usr/lib/udev/rules.d/61-validity-no-persist.rules   (re-enumerate USB on wake)"
        ui_sub  "/usr/lib/systemd/system-sleep/fprintd-reset         (clear stale fprintd on wake)"
        ui_sub  "/usr/lib/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
    else
        ui_plan "SKIP"  "Skip S3 suspend/resume fixes (--no-wake-fixes)"
    fi

    if (( PAM_READY )); then
        ui_plan "PAM"   "PAM fingerprint login/sudo already enabled (authselect)"
    else
        ui_plan "PAM"   "Enable fingerprint auth for sudo & lock screen (authselect)"
    fi

    if (( ! SKIP_VERSIONLOCK )); then
        ui_plan "LOCK"  "Pin libfprint so 'dnf upgrade' won't overwrite the patched driver"
    else
        ui_plan "SKIP"  "Skip dnf versionlock (--no-versionlock)"
    fi

    if (( SKIP_DATA )); then
        ui_plan "SKIP"  "Skip Synaptics/Lenovo blob download (--skip-data)"
    elif (( DATA_READY )); then
        ui_plan "DATA"  "Firmware & crypto blobs already present in ${VALIDITY_DATA_DIR}/"
    else
        ui_plan "DATA"  "Download & SHA-verify Synaptics/Lenovo blobs -> ${VALIDITY_DATA_DIR}/"
    fi

    if (( INIT_SENSOR )); then
        ui_plan "GATE"  "Temporarily allow sensor flash writes to pair a fresh reader, then re-lock"
    else
        ui_plan "GATE"  "Keep sensor flash writes locked (preserves your existing pairing)"
    fi
}

print_plan_aerynos() {
    ui_header "t480-libfprint-fingerprint — Installer (AerynOS ${AERYNOS_VER})"
    printf "  %sTarget device:%s  Synaptics %s:%s (Metallica MIS)\n" \
        "${C_DIM}" "${C_RESET}" "$USB_VENDOR" "$USB_PRODUCT"
    printf "  %sCurrent pkg:%s    %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

    if (( WAKE_FIXES_ONLY )); then
        ui_plan "CLEAN"  "Remove any old or experimental udev/systemd wake overrides"
        ui_plan "WRITE"  "Install the 3 suspend/resume fixes:"
        ui_sub  "/etc/udev/rules.d/61-validity-no-persist.rules      (re-enumerate USB on wake)"
        ui_sub  "/etc/systemd/system/fprintd-resume-reset.service    (clear stale fprintd on wake)"
        ui_sub  "/etc/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
        ui_plan "RELOAD" "Enable resume unit, reload systemd & udev, re-trigger ${USB_VENDOR}:${USB_PRODUCT}, restart fprintd"
        return 0
    fi

    if (( ! SKIP_BUILD )); then
        ui_plan "BUILD" "Fetch AerynOS's libfprint stone.yaml and build patched .stone package(s)"
        ui_sub  "Adds Validity ${USB_VENDOR}:${USB_PRODUCT} driver (MR !626), T480 fixes, fast probe, and unit tests"
        if (( INSTALL_DEPS )); then
            ui_sub "Installs boulder, curl, git, and python3 via moss first"
        fi
    else
        ui_plan "USE"   "Use already-built .stone package(s) from ${STONE_TOPDIR}/out/"
    fi

    if (( HAS_SYSTEM_MODEL )); then
        ui_plan "REPO"  "Index local moss repo in ${AERYNOS_REPO_DIR}/"
        ui_plan "MODEL" "/etc/moss/system-model.kdl detected — print KDL snippet for 'sudo moss sync -u'"
    else
        ui_plan "REPO"  "Index & register priority-${AERYNOS_REPO_PRIORITY} local moss repo (${AERYNOS_REPO_NAME}) in ${AERYNOS_REPO_DIR}/"
        ui_plan "PKG"   "Install patched libfprint + stock fprintd & fprintd-pam and run 'moss sync'"
    fi

    if (( ! SKIP_WAKE_FIXES )); then
        if (( ! SKIP_BUILD )); then
            ui_plan "STONE" "Bundle S3 suspend/resume fixes inside the .stone package (owned by moss):"
        else
            ui_plan "WAKE"  "Ensure S3 suspend/resume fixes are active (via .stone or /etc/)"
        fi
        ui_sub  "/usr/lib/udev/rules.d/61-validity-no-persist.rules   (re-enumerate USB on wake)"
        ui_sub  "/usr/lib/systemd/system-sleep/fprintd-reset         (clear stale fprintd on wake)"
        ui_sub  "/usr/lib/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
    else
        ui_plan "SKIP"  "Skip S3 suspend/resume fixes (--no-wake-fixes)"
    fi

    if (( PAM_READY )); then
        ui_plan "PAM"   "PAM fingerprint auth for sudo already configured (GDM/KDE ship fingerprint PAM natively)"
    else
        ui_plan "PAM"   "Configure stateless /etc/pam.d/sudo (& polkit-1) with pam_fprintd.so (GDM/KDE ship natively)"
    fi

    if (( SKIP_VERSIONLOCK )); then
        ui_plan "NOTE"  "--no-versionlock ignored on AerynOS (priority-${AERYNOS_REPO_PRIORITY} local repo pins patched libfprint)"
    fi

    if (( SKIP_DATA )); then
        ui_plan "SKIP"  "Skip Synaptics/Lenovo blob packaging (--skip-data)"
    elif (( DATA_PKG_READY )); then
        ui_plan "DATA"  "libfprint-validity-data already packaged and verified in ${VALIDITY_DATA_DIR}/"
    else
        ui_plan "DATA"  "Download, verify, and package blobs -> libfprint-validity-data .stone (survives moss swaps)"
    fi

    if (( HAS_SYSTEM_MODEL && INIT_SENSOR )); then
        ui_plan "GATE"  "Defer --init-sensor until /etc/moss/system-model.kdl is synced"
    elif (( INIT_SENSOR )); then
        ui_plan "GATE"  "Temporarily allow sensor flash writes to pair a fresh reader, then re-lock"
    else
        ui_plan "GATE"  "Keep sensor flash writes locked (preserves your existing pairing)"
    fi
}

print_plan_arch() {
    ui_header "t480-libfprint-fingerprint — Installer (${ARCH_NAME})"
    printf "  %sTarget device:%s  Synaptics %s:%s (Metallica MIS)\n" \
        "${C_DIM}" "${C_RESET}" "$USB_VENDOR" "$USB_PRODUCT"
    printf "  %sCurrent pkg:%s    %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

    if (( WAKE_FIXES_ONLY )); then
        ui_plan "CLEAN"  "Remove any old or experimental udev/systemd wake overrides"
        ui_plan "WRITE"  "Install the 3 suspend/resume fixes:"
        ui_sub  "/etc/udev/rules.d/61-validity-no-persist.rules   (re-enumerate USB on wake)"
        ui_sub  "/usr/lib/systemd/system-sleep/fprintd-reset         (clear stale fprintd on wake)"
        ui_sub  "/etc/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
        ui_plan "RELOAD" "Reload systemd & udev, re-trigger ${USB_VENDOR}:${USB_PRODUCT}, and restart fprintd if running"
        return 0
    fi

    if (( ! SKIP_BUILD )); then
        ui_plan "BUILD" "Fetch Arch's libfprint PKGBUILD and build ${ARCH_PKGNAME} via makepkg"
        ui_sub  "Adds Validity ${USB_VENDOR}:${USB_PRODUCT} driver (MR !626), T480 fixes, and fast probe"
        if (( INSTALL_DEPS )); then
            ui_sub "Installs base-devel/curl/git/python via pacman and makedepends via makepkg -s"
        fi
    else
        ui_plan "USE"   "Use already-built .pkg.tar.* package(s) from ${ARCH_TOPDIR}/out/"
    fi

    ui_plan "PKG"   "Install ${ARCH_PKGNAME} (provides/conflicts libfprint) + stock fprintd via pacman"

    if (( ! SKIP_WAKE_FIXES )); then
        if (( ! SKIP_BUILD )); then
            ui_plan "WAKE" "Bundle S3 suspend/resume fixes inside ${ARCH_PKGNAME} (owned by pacman):"
        else
            ui_plan "WAKE" "Ensure S3 suspend/resume fixes are active (via package or /etc/)"
        fi
        ui_sub  "/usr/lib/udev/rules.d/61-validity-no-persist.rules   (re-enumerate USB on wake)"
        ui_sub  "/usr/lib/systemd/system-sleep/fprintd-reset         (clear stale fprintd on wake)"
        ui_sub  "/usr/lib/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
    else
        ui_plan "SKIP"  "Skip S3 suspend/resume fixes (--no-wake-fixes)"
    fi

    if (( PAM_READY )); then
        ui_plan "PAM"   "PAM fingerprint auth for sudo already configured"
    else
        ui_plan "PAM"   "Add pam_fprintd.so to /etc/pam.d/sudo (& /etc/pam.d/polkit-1 if unmanaged)"
    fi

    if (( SKIP_VERSIONLOCK )); then
        ui_plan "NOTE"  "--no-versionlock ignored on Arch (${ARCH_PKGNAME} provides/conflicts libfprint)"
    fi

    if (( SKIP_DATA )); then
        ui_plan "SKIP"  "Skip Synaptics/Lenovo blob packaging (--skip-data)"
    elif (( DATA_PKG_READY && DATA_READY )); then
        ui_plan "DATA"  "${ARCH_DATA_PKGNAME} already installed and verified in ${VALIDITY_DATA_DIR}/"
    else
        ui_plan "DATA"  "Download, verify, and package blobs -> ${ARCH_DATA_PKGNAME} (owned by pacman)"
    fi

    if (( INIT_SENSOR )); then
        ui_plan "GATE"  "Temporarily allow sensor flash writes to pair a fresh reader, then re-lock"
    else
        ui_plan "GATE"  "Keep sensor flash writes locked (preserves your existing pairing)"
    fi
}

print_plan() {
    if [[ "$DISTRO" == "fedora" ]]; then
        print_plan_fedora
    elif [[ "$DISTRO" == "arch" ]]; then
        print_plan_arch
    else
        print_plan_aerynos
    fi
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
        if ! read -r -p "${C_BOLD}Proceed with these changes? [y/N] ${C_RESET}" reply; then
            printf "\nAborted.\n"
            exit 0
        fi
        case "$reply" in
            [yY]|[yY][eE][sS]) ;;
            *) printf "Aborted.\n"; exit 0 ;;
        esac
    fi
}

find_main_rpm() {
    local rpm_dir="$1"
    local had_nullglob=0
    local candidate=""
    local newest=""

    [[ -d "$rpm_dir" ]] || return 1

    if shopt -q nullglob; then
        had_nullglob=1
    fi
    shopt -s nullglob

    for candidate in "$rpm_dir"/libfprint-[0-9]*.rpm; do
        case "$candidate" in
            *-debug*|*-devel*|*-tests*) continue ;;
        esac
        if [[ -z "$newest" || "$candidate" -nt "$newest" ]]; then
            newest="$candidate"
        fi
    done

    if (( ! had_nullglob )); then
        shopt -u nullglob
    fi

    [[ -n "$newest" ]] || return 1
    printf '%s\n' "$newest"
}

find_main_stone() {
    local stone_dir="$1"
    local had_nullglob=0
    local candidate=""
    local newest=""

    [[ -d "$stone_dir" ]] || return 1

    if shopt -q nullglob; then
        had_nullglob=1
    fi
    shopt -s nullglob

    for candidate in "$stone_dir"/libfprint-[0-9]*.stone; do
        case "${candidate##*/}" in
            libfprint-validity-data-*|*-dbginfo-*|*-devel-*|*-docs-*) continue ;;
        esac
        if [[ -z "$newest" || "$candidate" -nt "$newest" ]]; then
            newest="$candidate"
        fi
    done

    if (( ! had_nullglob )); then
        shopt -u nullglob
    fi

    [[ -n "$newest" ]] || return 1
    printf '%s\n' "$newest"
}

step_build_rpm() {
    local build_script="$ROOT_DIR/scripts/build-rpm.sh"
    local -a build_args=()

    if [[ ! -f "$build_script" ]]; then
        ui_err "Missing build script: $build_script"
        exit 1
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Building patched libfprint RPM"
    if (( INSTALL_DEPS )); then
        build_args+=(--install-deps)
    fi
    if (( SKIP_WAKE_FIXES )); then
        build_args+=(--no-wake-fixes)
    fi
    "$build_script" "${build_args[@]}"
    ui_ok "RPM built successfully"
}

step_install_packages() {
    local arch=""
    local main_rpm=""
    local new_nevra=""
    local -a install_args=(install -y)

    arch="$(uname -m)"
    main_rpm="$(find_main_rpm "$TOPDIR/RPMS/$arch" || true)"

    if [[ -z "$main_rpm" || ! -f "$main_rpm" ]]; then
        ui_err "Could not find built libfprint RPM in $TOPDIR/RPMS/$arch"
        exit 1
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Installing ${main_rpm##*/} + fprintd"
    run_root "$DNF" versionlock delete libfprint >/dev/null 2>&1 || true

    new_nevra="$(rpm -qp --nodigest --nosignature --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$main_rpm")"
    if rpm -q "$new_nevra" >/dev/null 2>&1; then
        run_root "$DNF" reinstall -y "$main_rpm"
        run_root "$DNF" install -y fprintd fprintd-pam
    else
        if (( DNF_IS_DNF5 )); then
            install_args+=(--allow-downgrade)
        fi
        install_args+=("$main_rpm" fprintd fprintd-pam)
        run_root "$DNF" "${install_args[@]}"
    fi
    ui_ok "Installed $new_nevra"
}

step_build_stone() {
    local build_script="$ROOT_DIR/scripts/build-stone.sh"
    local -a build_args=()

    if [[ ! -f "$build_script" ]]; then
        ui_err "Missing build script: $build_script"
        exit 1
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Building patched libfprint .stone package(s)"
    if (( INSTALL_DEPS )); then
        build_args+=(--install-deps)
    fi
    if (( SKIP_WAKE_FIXES )); then
        build_args+=(--no-wake-fixes)
    fi
    "$build_script" "${build_args[@]}"
    ui_ok ".stone package(s) built successfully"
}

step_build_data_stone() {
    local data_script="$ROOT_DIR/scripts/build-data-stone.sh"

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Packaging verified validity runtime data (.stone)"

    if (( SKIP_DATA )); then
        ui_skip "Data packaging (--skip-data)"
        return 0
    fi

    if (( DATA_PKG_READY )); then
        ui_skip "libfprint-validity-data already packaged and verified"
        return 0
    fi

    if [[ ! -f "$data_script" ]]; then
        ui_err "Missing data packaging script: $data_script"
        exit 1
    fi

    if (( INSTALL_DEPS )) && ! command -v boulder >/dev/null 2>&1; then
        run_root moss -y pkg add boulder python3
    fi

    "$data_script" --output "$STONE_TOPDIR/data-out"
    ui_ok "Built libfprint-validity-data .stone"
}

print_system_model_snippet() {
    local include_data="$1"
    printf "\n"
    ui_warn "/etc/moss/system-model.kdl is active — imperative 'moss repo/pkg' changes are disabled."
    cat <<EOF

Add the following to /etc/moss/system-model.kdl, then run 'sudo moss sync -u':

  repositories {
      // ...your existing repositories...
      ${AERYNOS_REPO_NAME} {
          description "Local patched libfprint for ThinkPad T480 (${USB_VENDOR}:${USB_PRODUCT})"
          uri "file://${AERYNOS_REPO_DIR}/stone.index"
          priority ${AERYNOS_REPO_PRIORITY}
      }
  }

  packages {
      // ...your existing packages...
      fprintd
      fprintd-pam
      libfprint
EOF
    if (( include_data )); then
        printf '      libfprint-validity-data\n'
    fi
    printf '  }\n\n'
}

step_install_aerynos_packages() {
    local main_stone=""
    local data_stone=""
    local had_nullglob=0
    local f=""
    local has_data_pkg=0
    local -a staged_stones=()
    local -a pkgs=(fprintd fprintd-pam libfprint)

    main_stone="$(find_main_stone "$STONE_TOPDIR/out" || true)"
    if [[ -z "$main_stone" || ! -f "$main_stone" ]]; then
        ui_err "Could not find built libfprint .stone in $STONE_TOPDIR/out"
        exit 1
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Indexing local moss repo & installing ${main_stone##*/}"

    run_root mkdir -p "$AERYNOS_REPO_DIR"

    if shopt -q nullglob; then
        had_nullglob=1
    fi
    shopt -s nullglob

    for f in "$AERYNOS_REPO_DIR"/libfprint-*.stone; do
        case "${f##*/}" in
            libfprint-validity-data-*) continue ;;
        esac
        run_root rm -f "$f"
    done

    for f in "$STONE_TOPDIR/out"/libfprint-*.stone; do
        case "${f##*/}" in
            *-dbginfo-*) continue ;;
        esac
        staged_stones+=("$f")
    done
    if (( ${#staged_stones[@]} > 0 )); then
        run_root cp -f "${staged_stones[@]}" "$AERYNOS_REPO_DIR/"
    fi

    if (( ! SKIP_DATA )); then
        for data_stone in "$STONE_TOPDIR/data-out"/libfprint-validity-data-*.stone; do
            case "${data_stone##*/}" in
                *-dbginfo-*) continue ;;
            esac
            run_root rm -f "$AERYNOS_REPO_DIR"/libfprint-validity-data-*.stone
            run_root cp -f "$data_stone" "$AERYNOS_REPO_DIR/"
            has_data_pkg=1
            break
        done
        if (( ! has_data_pkg )); then
            for data_stone in "$AERYNOS_REPO_DIR"/libfprint-validity-data-*.stone; do
                has_data_pkg=1
                break
            done
        fi
    fi

    if (( ! had_nullglob )); then
        shopt -u nullglob
    fi

    run_root moss index -i "$AERYNOS_REPO_DIR"

    if (( HAS_SYSTEM_MODEL )); then
        print_system_model_snippet "$has_data_pkg"
        ui_ok "Indexed ${AERYNOS_REPO_DIR}/stone.index"
        return 0
    fi

    run_root moss repo remove "$AERYNOS_REPO_NAME" >/dev/null 2>&1 || true
    run_root moss repo add "$AERYNOS_REPO_NAME" "file://${AERYNOS_REPO_DIR}/stone.index" \
        -c "Local patched libfprint for ThinkPad T480 (${USB_VENDOR}:${USB_PRODUCT})" \
        -p "$AERYNOS_REPO_PRIORITY"

    if (( has_data_pkg )); then
        pkgs+=(libfprint-validity-data)
    fi

    run_root moss -y pkg add "${pkgs[@]}"
    run_root moss -y sync
    ui_ok "Installed $(moss_installed_pkg libfprint || printf '%s' "${main_stone##*/}")"
}

find_newest_arch_pkg() {
    local pkg_dir="$1"
    local prefix="$2"
    local had_nullglob=0
    local candidate=""
    local newest=""

    [[ -d "$pkg_dir" ]] || return 1

    if shopt -q nullglob; then
        had_nullglob=1
    fi
    shopt -s nullglob

    for candidate in "$pkg_dir"/"${prefix}"-[0-9]*.pkg.tar.*; do
        case "${candidate##*/}" in
            *-debug-*.pkg.tar.*|*.sig) continue ;;
        esac
        if [[ -z "$newest" || "$candidate" -nt "$newest" ]]; then
            newest="$candidate"
        fi
    done

    if (( ! had_nullglob )); then
        shopt -u nullglob
    fi

    [[ -n "$newest" ]] || return 1
    printf '%s\n' "$newest"
}

step_build_arch_pkg() {
    local build_script="$ROOT_DIR/scripts/build-pkg.sh"
    local -a build_args=()

    if [[ ! -f "$build_script" ]]; then
        ui_err "Missing build script: $build_script"
        exit 1
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Building ${ARCH_PKGNAME} package with makepkg"
    if (( INSTALL_DEPS )); then
        build_args+=(--install-deps)
    fi
    if (( SKIP_WAKE_FIXES )); then
        build_args+=(--no-wake-fixes)
    fi
    "$build_script" "${build_args[@]}"
    ui_ok "Built ${ARCH_PKGNAME} package"
}

step_build_arch_data_pkg() {
    local src_pkgbuild="$ROOT_DIR/arch/libfprint-validity-t480-data/PKGBUILD"
    local data_pkg_dir="$ARCH_TOPDIR/data-pkg"
    local data_out_dir="$ARCH_TOPDIR/data-out"

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Packaging verified validity runtime data (${ARCH_DATA_PKGNAME})"

    if (( SKIP_DATA )); then
        ui_skip "Data packaging (--skip-data)"
        return 0
    fi

    if (( DATA_PKG_READY && DATA_READY )); then
        ui_skip "${ARCH_DATA_PKGNAME} already installed and verified"
        return 0
    fi

    if [[ ! -f "$src_pkgbuild" ]]; then
        ui_err "Missing data PKGBUILD: $src_pkgbuild"
        exit 1
    fi

    rm -rf "$data_pkg_dir" "$data_out_dir"
    mkdir -p "$data_pkg_dir" "$data_out_dir"

    python3 - "$src_pkgbuild" "$data_pkg_dir/PKGBUILD" "$ROOT_DIR" "$DATA_READY" "$VALIDITY_DATA_DIR" <<'PY'
import re, sys
from pathlib import Path

src, dst, root_dir, data_ready, data_dir = sys.argv[1:]
text = Path(src).read_text(encoding="utf-8")
text = re.sub(r"source=\(.*?\)\nsha256sums=\(.*?\)\n", "", text, flags=re.DOTALL)
text = text.replace("$srcdir/t480-libfprint-fingerprint", root_dir)
if data_ready == "1":
    text = text.replace(
        '--fetch --fetch-firmware --output "$srcdir/validity-data"',
        f'--verify --output "{data_dir}"',
    )
    text = text.replace(
        'cp -a "$srcdir/validity-data/."',
        f'cp -a "{data_dir}/."',
    )
    text = re.sub(r"\n  python3 [^\n]*--verify --output \"\$srcdir/validity-data\"", "", text)
Path(dst).write_text(text, encoding="utf-8")
PY

    (cd "$data_pkg_dir" && PKGDEST="$data_out_dir" makepkg -f --noconfirm)
    ui_ok "Built ${ARCH_DATA_PKGNAME} package"
}

step_install_arch_packages() {
    local main_pkg=""
    local data_pkg=""
    local -a local_pkgs=()

    main_pkg="$(find_newest_arch_pkg "$ARCH_TOPDIR/out" "$ARCH_PKGNAME" || true)"
    if [[ -z "$main_pkg" || ! -f "$main_pkg" ]]; then
        ui_err "Could not find built ${ARCH_PKGNAME} package in $ARCH_TOPDIR/out"
        exit 1
    fi
    local_pkgs+=("$main_pkg")

    if (( ! SKIP_DATA && !(DATA_PKG_READY && DATA_READY) )); then
        data_pkg="$(find_newest_arch_pkg "$ARCH_TOPDIR/data-out" "$ARCH_DATA_PKGNAME" || true)"
        if [[ -n "$data_pkg" && -f "$data_pkg" ]]; then
            local_pkgs+=("$data_pkg")
        fi
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Installing ${main_pkg##*/} + fprintd via pacman"
    local -a pacman_u_args=(pacman -U --ask 4 --noconfirm)
    if (( ! SKIP_DATA && DATA_READY && ! DATA_PKG_READY && ${#local_pkgs[@]} > 1 )); then
        pacman_u_args+=(--overwrite "${VALIDITY_DATA_DIR}/*")
    fi
    # --ask 4 auto-confirms replacing conflicting stock 'libfprint' with our provider atomically.
    run_root "${pacman_u_args[@]}" "${local_pkgs[@]}"
    run_root pacman -S --needed --noconfirm fprintd
    ui_ok "Installed $(pacman -Q "$ARCH_PKGNAME" 2>/dev/null || printf '%s' "${main_pkg##*/}")"
}

step_wake_fixes() {
    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Applying S3 suspend/resume fixes"

    run_root rm -f \
        /etc/udev/rules.d/61-validity-wake.rules \
        /etc/systemd/system/fprintd.service.d/10-validity-wake.conf \
        /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf
    run_root rmdir --ignore-fail-on-non-empty \
        /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d 2>/dev/null || true

    if (( ! WAKE_FIXES_ONLY )) && [[ -f /usr/lib/udev/rules.d/61-validity-no-persist.rules ]]; then
        run_root rm -f \
            /etc/udev/rules.d/61-validity-no-persist.rules \
            /etc/systemd/system/fprintd.service.d/10-wait-usb.conf
        run_root rmdir --ignore-fail-on-non-empty \
            /etc/systemd/system/fprintd.service.d 2>/dev/null || true
        if [[ -f "$AERYNOS_RESUME_UNIT" ]]; then
            run_root systemctl disable fprintd-resume-reset.service 2>/dev/null || true
            run_root rm -f "$AERYNOS_RESUME_UNIT"
        fi
        if [[ "$DISTRO" == "fedora" ]]; then
            ui_ok "Wake fixes active via RPM (/usr/lib/); removed legacy /etc/ overrides"
        elif [[ "$DISTRO" == "arch" ]]; then
            ui_ok "Wake fixes active via pacman package (/usr/lib/); removed legacy /etc/ overrides"
        else
            ui_ok "Wake fixes active via .stone (/usr/lib/); removed legacy /etc/ overrides"
        fi
    else
        run_root install -Dm0644 "$ROOT_DIR/system/61-validity-no-persist.rules" \
            /etc/udev/rules.d/61-validity-no-persist.rules
        run_root install -Dm0644 "$ROOT_DIR/system/10-wait-usb.conf" \
            /etc/systemd/system/fprintd.service.d/10-wait-usb.conf
        if [[ "$DISTRO" == "fedora" || "$DISTRO" == "arch" ]]; then
            run_root install -Dm0755 "$ROOT_DIR/system/fprintd-reset" \
                /usr/lib/systemd/system-sleep/fprintd-reset
            ui_ok "Installed wake fixes into /etc/ and /usr/lib/systemd/system-sleep/"
        else
            # AerynOS manages /usr atomically with moss; systemd-sleep ignores /etc/systemd/system-sleep/.
            cat <<'EOF' | run_root install -Dm0644 /dev/stdin "$AERYNOS_RESUME_UNIT"
[Unit]
Description=Reset fprintd after suspend/hibernate for Validity 06cb:009a
After=suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

[Service]
Type=oneshot
ExecStart=-/usr/bin/systemctl stop fprintd.service

[Install]
WantedBy=suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
EOF
            run_root systemctl daemon-reload
            run_root systemctl enable fprintd-resume-reset.service
            ui_ok "Installed wake fixes into /etc/udev/rules.d/ and /etc/systemd/system/"
        fi
    fi

    run_root systemctl daemon-reload
    run_root udevadm control --reload
    run_root udevadm trigger --settle --subsystem-match=usb \
        --attr-match="idVendor=${USB_VENDOR}" --attr-match="idProduct=${USB_PRODUCT}" || true
    run_root systemctl try-restart fprintd.service 2>/dev/null || true
}

step_pam_and_lock() {
    local lock_pkg="dnf-plugins-core"
    if (( DNF_IS_DNF5 )); then
        lock_pkg="dnf5-plugins"
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Configuring PAM & package lock"

    if command -v authselect >/dev/null 2>&1; then
        if ! pam_fingerprint_enabled; then
            run_root authselect enable-feature with-fingerprint
            ui_ok "Enabled PAM 'with-fingerprint' via authselect"
        else
            ui_skip "authselect 'with-fingerprint' already enabled"
        fi
    else
        ui_skip "authselect not found; skipping PAM configuration"
    fi

    if (( ! SKIP_VERSIONLOCK )); then
        if run_root "$DNF" versionlock add libfprint >/dev/null 2>&1; then
            ui_ok "Pinned libfprint with dnf versionlock"
        else
            ui_warn "versionlock failed (ensure ${lock_pkg} is installed)"
        fi
    else
        ui_skip "dnf versionlock (--no-versionlock)"
    fi
}

configure_aerynos_pam_file() {
    local pam_file="$1"
    local include_password="${2:-0}"
    if [[ -f "$pam_file" ]] && ! grep -qF "$PAM_MANAGED_MARKER" "$pam_file"; then
        if grep -q "pam_fprintd\.so" "$pam_file"; then
            ui_skip "${pam_file} already enables pam_fprintd.so"
        else
            ui_warn "${pam_file} has custom configuration; leaving untouched."
            ui_warn "To enable fingerprint auth there, add 'auth sufficient pam_fprintd.so' before 'auth include system-auth'."
        fi
        return 0
    fi

    {
        printf '#%%PAM-1.0\n'
        printf '%s (safe to remove via uninstall.sh)\n' "$PAM_MANAGED_MARKER"
        printf 'auth       required   pam_faillock.so preauth\n'
        printf 'auth       sufficient pam_fprintd.so\n'
        printf 'auth       include    system-auth\n'
        printf 'account    include    system-auth\n'
        if (( include_password )); then
            printf 'password   include    system-auth\n'
        fi
        printf 'session    include    system-auth\n'
    } | run_root install -Dm0644 /dev/stdin "$pam_file"
    ui_ok "Configured ${pam_file} for fingerprint authentication"
}

step_pam_aerynos() {
    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Configuring PAM for sudo & polkit"

    configure_aerynos_pam_file "/etc/pam.d/sudo" 0
    if [[ -f /usr/share/defaults/pam.d/polkit-1 || -f /etc/pam.d/polkit-1 ]]; then
        configure_aerynos_pam_file "/etc/pam.d/polkit-1" 1
    fi
    ui_ok "GDM & KDE fingerprint PAM configs are shipped natively by AerynOS"
}

insert_arch_pam_fprintd() {
    local src_file="$1"
    local dst_file="$2"
    local tmp_file=""
    tmp_file="$(mktemp)"
    if ! python3 - "$src_file" "$PAM_MANAGED_MARKER" > "$tmp_file" <<'PY'
import re, sys
from pathlib import Path

src, marker = Path(sys.argv[1]), sys.argv[2]
lines = src.read_text(encoding="utf-8").splitlines(keepends=True)
snippet = [
    f"{marker} (safe to remove via uninstall.sh)\n",
    "auth       sufficient pam_fprintd.so\n",
]

out = []
inserted = False
for line in lines:
    if not inserted and re.match(r"^\s*-?auth\b", line):
        out.extend(snippet)
        inserted = True
    out.append(line)

if not inserted:
    out.extend(snippet)

sys.stdout.write("".join(out))
PY
    then
        rm -f "$tmp_file"
        return 1
    fi
    run_root install -Dm0644 "$tmp_file" "$dst_file"
    rm -f "$tmp_file"
}

step_pam_arch() {
    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Configuring PAM for sudo & polkit"

    if [[ -f /etc/pam.d/sudo ]]; then
        if grep -q "pam_fprintd\.so" /etc/pam.d/sudo; then
            ui_skip "/etc/pam.d/sudo already enables pam_fprintd.so"
        else
            insert_arch_pam_fprintd /etc/pam.d/sudo /etc/pam.d/sudo
            ui_ok "Added pam_fprintd.so to /etc/pam.d/sudo"
        fi
    else
        ui_warn "/etc/pam.d/sudo not found; add 'auth sufficient pam_fprintd.so' manually"
    fi

    if [[ -f /etc/pam.d/polkit-1 ]]; then
        if grep -q "pam_fprintd\.so" /etc/pam.d/polkit-1; then
            ui_skip "/etc/pam.d/polkit-1 already enables pam_fprintd.so"
        else
            ui_warn "/etc/pam.d/polkit-1 has custom configuration; leaving untouched."
            ui_warn "To enable fingerprint auth there, add 'auth sufficient pam_fprintd.so' before 'auth include system-auth'."
        fi
    elif [[ -f /usr/lib/pam.d/polkit-1 ]]; then
        insert_arch_pam_fprintd /usr/lib/pam.d/polkit-1 /etc/pam.d/polkit-1
        ui_ok "Created /etc/pam.d/polkit-1 with pam_fprintd.so"
    fi
}

step_runtime_data() {
    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Checking validity runtime data"

    if (( SKIP_DATA )); then
        ui_skip "Data extraction (--skip-data)"
    elif (( DATA_READY )); then
        ui_skip "${VALIDITY_DATA_DIR}/ already populated"
    else
        run_root python3 "$ROOT_DIR/scripts/extract-validity-data.py" --fetch --fetch-firmware
        ui_ok "Populated and verified ${VALIDITY_DATA_DIR}/"
    fi
}

cleanup_flash_gate() {
    (( FLASH_GATE_ACTIVE == 1 )) || return 0
    FLASH_GATE_ACTIVE=0
    run_root rm -f "$RUNTIME_DROPIN" || true
    run_root rmdir --ignore-fail-on-non-empty "$RUNTIME_DROPIN_DIR" 2>/dev/null || true
    run_root systemctl daemon-reload || true
    run_root systemctl stop fprintd.service 2>/dev/null || true
}

step_init_sensor() {
    local target_user=""

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Initializing fresh sensor (temporary flash-write gate)"

    trap cleanup_flash_gate EXIT
    FLASH_GATE_ACTIVE=1

    printf '[Service]\nEnvironment=LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1\n' | \
        run_root install -Dm0644 /dev/stdin "$RUNTIME_DROPIN"
    run_root systemctl daemon-reload
    run_root systemctl restart fprintd.service

    target_user="${SUDO_USER:-${USER:-$(id -un)}}"
    if fprintd-list "$target_user"; then
        ui_ok "Sensor initialized"
    else
        ui_warn "fprintd-list exited non-zero; check sensor status after installation"
    fi

    cleanup_flash_gate
    ui_ok "Flash-write gate re-locked"
}

print_summary() {
    if (( WAKE_FIXES_ONLY )); then
        ui_header "Done"
        ui_ok "S3 wake fixes updated."
        printf "\n"
        return 0
    fi

    ui_header "Installation Complete"
    if [[ "$DISTRO" == "fedora" ]]; then
        printf "  %sInstalled:%s  %s\n" "${C_DIM}" "${C_RESET}" "$(rpm -q libfprint 2>/dev/null || printf '%s' "unknown")"
    elif [[ "$DISTRO" == "arch" ]]; then
        printf "  %sInstalled:%s  %s\n" "${C_DIM}" "${C_RESET}" "$(pacman -Q "$ARCH_PKGNAME" 2>/dev/null || printf '%s' "unknown")"
    else
        printf "  %sInstalled:%s  %s\n" "${C_DIM}" "${C_RESET}" "$(moss_installed_pkg libfprint || printf '%s' "pending system-model sync")"
    fi
    printf "  %sVerify:%s     fprintd-list \"\$USER\" && fprintd-enroll\n" "${C_DIM}" "${C_RESET}"
    printf "  %sRollback:%s   ./uninstall.sh\n\n" "${C_DIM}" "${C_RESET}"
}

cleanup_build_artifacts() {
    if (( ! SKIP_BUILD && ! KEEP_BUILD )); then
        if [[ "$DISTRO" == "fedora" ]]; then
            rm -rf "$TOPDIR"
        elif [[ "$DISTRO" == "arch" ]]; then
            rm -rf "$ARCH_TOPDIR"
        else
            rm -rf "$STONE_TOPDIR"
        fi
    elif [[ "$DISTRO" == "aerynos" ]]; then
        rm -rf "$STONE_TOPDIR/data-out"
    elif [[ "$DISTRO" == "arch" ]]; then
        rm -rf "$ARCH_TOPDIR/data-out"
    fi
}

main() {
    init_colors
    parse_args "$@"
    validate_args
    preflight_check
    print_plan
    confirm_proceed
    require_runtime_tools

    if (( WAKE_FIXES_ONLY )); then
        TOTAL_STEPS=1
        step_wake_fixes
        print_summary
        return 0
    fi

    if [[ "$DISTRO" == "fedora" ]]; then
        TOTAL_STEPS=3 # pkg + pam/lock + data
        if (( ! SKIP_BUILD )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi
        if (( ! SKIP_WAKE_FIXES )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi
        if (( INIT_SENSOR )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi

        if (( ! SKIP_BUILD )); then
            step_build_rpm
        fi
        step_install_packages
        if (( ! SKIP_WAKE_FIXES )); then
            step_wake_fixes
        fi
        step_pam_and_lock
        step_runtime_data
        if (( INIT_SENSOR )); then
            step_init_sensor
        fi
    elif [[ "$DISTRO" == "arch" ]]; then
        TOTAL_STEPS=3 # data-pkg + pkg install + pam
        if (( ! SKIP_BUILD )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi
        if (( ! SKIP_WAKE_FIXES )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi
        if (( INIT_SENSOR )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi

        if (( ! SKIP_BUILD )); then
            step_build_arch_pkg
        fi
        step_build_arch_data_pkg
        step_install_arch_packages
        if (( ! SKIP_WAKE_FIXES )); then
            step_wake_fixes
        fi
        step_pam_arch
        if (( INIT_SENSOR )); then
            step_init_sensor
        fi
    else
        TOTAL_STEPS=3 # data-stone + pkg/index + pam
        if (( ! SKIP_BUILD )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi
        if (( ! SKIP_WAKE_FIXES )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi
        if (( INIT_SENSOR && ! HAS_SYSTEM_MODEL )); then
            TOTAL_STEPS=$((TOTAL_STEPS + 1))
        fi

        if (( ! SKIP_BUILD )); then
            step_build_stone
        fi
        step_build_data_stone
        step_install_aerynos_packages
        if (( ! SKIP_WAKE_FIXES )); then
            step_wake_fixes
        fi
        step_pam_aerynos
        if (( INIT_SENSOR )); then
            if (( HAS_SYSTEM_MODEL )); then
                ui_warn "Skipping --init-sensor: sync /etc/moss/system-model.kdl first, then run fprintd-list with LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1 once."
            else
                step_init_sensor
            fi
        fi
    fi
    cleanup_build_artifacts
    print_summary
}

main "$@"
