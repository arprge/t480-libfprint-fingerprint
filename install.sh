#!/usr/bin/bash
set -euo pipefail

# Install patched libfprint RPM + native fprintd + S3 suspend/resume fixes on Fedora.
# Run as a normal user (uses sudo for privileged steps) or as root.

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TOPDIR="${RPMBUILD_TOPDIR:-$ROOT_DIR/rpmbuild}"

readonly VALIDITY_DATA_DIR="/usr/share/libfprint/validity"
readonly USB_VENDOR="06cb"
readonly USB_PRODUCT="009a"
readonly RUNTIME_DROPIN_DIR="/run/systemd/system/fprintd.service.d"
readonly RUNTIME_DROPIN="${RUNTIME_DROPIN_DIR}/99-allow-flash-writes.conf"

# CLI option defaults
SKIP_BUILD=0
SKIP_VERSIONLOCK=0
SKIP_DATA=0
SKIP_WAKE_FIXES=0
WAKE_FIXES_ONLY=0
INSTALL_DEPS=0
INIT_SENSOR=0
DRY_RUN=0
ASSUME_YES=0

# Runtime state
DNF=""
DNF_IS_DNF5=0
FEDORA_VER="?"
CUR_LIBFPRINT="not installed"
DATA_READY=0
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

Options:
  --install-deps      Install RPM build dependencies + innoextract before building
  --skip-build        Skip building RPMs (use already-built RPMs in rpmbuild/RPMS/)
  --skip-data         Skip downloading/extracting ${VALIDITY_DATA_DIR}/ blobs
  --no-wake-fixes     Skip installing S3 suspend/resume udev & systemd hooks
  --wake-fixes-only   Only install/update S3 wake fixes (skip RPM build/install & data)
  --init-sensor       Allow one-time flash write/pairing for a fresh, uninitialized sensor
  --no-versionlock    Do not pin libfprint with dnf versionlock
  --dry-run           Print planned system changes and exit without modifying anything
  -y, --yes           Skip interactive confirmation prompt
  -h, --help          Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --skip-build)      SKIP_BUILD=1; shift ;;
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
        ui_err "Neither dnf5 nor dnf was found. This installer targets Fedora."
        exit 1
    fi
    if [[ "${DNF##*/}" == "dnf5" ]]; then
        DNF_IS_DNF5=1
    fi

    if (( EUID != 0 )) && ! command -v sudo >/dev/null 2>&1; then
        ui_err "sudo is required when not running as root."
        exit 1
    fi
}

pam_fingerprint_enabled() {
    local out=""
    command -v authselect >/dev/null 2>&1 || return 1
    out="$(authselect current 2>/dev/null || true)"
    [[ "$out" == *"with-fingerprint"* ]]
}

validity_data_ready() {
    if command -v python3 >/dev/null 2>&1 && [[ -f "$ROOT_DIR/scripts/extract-validity-data.py" ]]; then
        python3 "$ROOT_DIR/scripts/extract-validity-data.py" --verify >/dev/null 2>&1
        return $?
    fi
    [[ -f "$VALIDITY_DATA_DIR/06cb_009a/init.bin" && -f "$VALIDITY_DATA_DIR/6_07f_lenovo_mis_qm.xpfwext" ]]
}

preflight_check() {
    local raw_ver=""
    raw_ver="$(rpm -E %fedora 2>/dev/null || true)"
    if [[ "$raw_ver" =~ ^[0-9]+$ ]]; then
        FEDORA_VER="$raw_ver"
    else
        FEDORA_VER="?"
    fi

    CUR_LIBFPRINT="$(rpm -q libfprint 2>/dev/null || printf '%s' "not installed")"

    if validity_data_ready; then
        DATA_READY=1
    else
        DATA_READY=0
    fi

    if pam_fingerprint_enabled; then
        PAM_READY=1
    else
        PAM_READY=0
    fi
}

print_plan() {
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
        ui_ok "Wake fixes active via RPM (/usr/lib/); removed legacy /etc/ overrides"
    else
        run_root install -Dm0644 "$ROOT_DIR/system/61-validity-no-persist.rules" \
            /etc/udev/rules.d/61-validity-no-persist.rules
        run_root install -Dm0755 "$ROOT_DIR/system/fprintd-reset" \
            /usr/lib/systemd/system-sleep/fprintd-reset
        run_root install -Dm0644 "$ROOT_DIR/system/10-wait-usb.conf" \
            /etc/systemd/system/fprintd.service.d/10-wait-usb.conf
        ui_ok "Installed wake fixes into /etc/ and /usr/lib/systemd/system-sleep/"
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

step_runtime_data() {
    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Checking validity runtime data"

    if (( SKIP_DATA )); then
        ui_skip "Data extraction (--skip-data)"
    elif (( DATA_READY )); then
        ui_skip "${VALIDITY_DATA_DIR}/ already populated"
    else
        if ! command -v innoextract >/dev/null 2>&1; then
            ui_ok "Installing innoextract to unpack Lenovo firmware extension..."
            run_root "$DNF" install -y innoextract
        fi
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
    printf "  %sInstalled:%s  %s\n" "${C_DIM}" "${C_RESET}" "$(rpm -q libfprint 2>/dev/null || printf '%s' "unknown")"
    printf "  %sVerify:%s     fprintd-list \"\$USER\" && fprintd-enroll\n" "${C_DIM}" "${C_RESET}"
    printf "  %sRollback:%s   ./uninstall.sh\n\n" "${C_DIM}" "${C_RESET}"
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
    print_summary
}

main "$@"
