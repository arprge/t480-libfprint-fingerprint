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
WAKE_FIXES_ONLY=0
INSTALL_DEPS=0
INIT_SENSOR=0
DRY_RUN=0
ASSUME_YES=0

# --- Terminal styling (respects NO_COLOR and non-TTY stdout) ---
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
ui_sub()  { printf "           %s%s%s\n" "${C_DIM}" "$1" "${C_RESET}"; }
ui_step() { printf "\n%s[%d/%d]%s %s%s%s\n" "${C_BOLD}${C_CYAN}" "$1" "$2" "${C_RESET}" "${C_BOLD}" "$3" "${C_RESET}"; }
ui_ok()   { printf "  %s[OK]%s   %s\n" "${C_GREEN}" "${C_RESET}" "$1"; }
ui_skip() { printf "  %s[SKIP]%s %s\n" "${C_DIM}" "${C_RESET}" "$1"; }
ui_warn() { printf "  %s[WARN]%s %s\n" "${C_YELLOW}" "${C_RESET}" "$1" >&2; }
ui_err()  { printf "  %s[ERR]%s  %s\n" "${C_RED}" "${C_RESET}" "$1" >&2; }

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --install-deps      Install RPM build dependencies + innoextract before building
  --skip-build        Skip building RPMs (use already-built RPMs in rpmbuild/RPMS/)
  --skip-data         Skip downloading/extracting /usr/share/libfprint/validity/ blobs
  --no-wake-fixes     Skip installing S3 suspend/resume udev & systemd hooks
  --wake-fixes-only   Only install/update S3 wake fixes (skip RPM build/install & data)
  --init-sensor       Allow one-time flash write/pairing for a fresh, uninitialized sensor
  --no-versionlock    Do not pin libfprint with dnf versionlock
  --dry-run           Print planned system changes and exit without modifying anything
  -y, --yes           Skip interactive confirmation prompt
  -h, --help          Show this help message
EOF
}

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
        *) ui_err "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# --- System pre-flight inspection (read-only) ---
FEDORA_VER="$(rpm -E %fedora 2>/dev/null || echo "?")"
CUR_LIBFPRINT="$(rpm -q libfprint 2>/dev/null || echo "not installed")"
DATA_READY=0
if [[ -f /usr/share/libfprint/validity/06cb_009a/init.bin && -f /usr/share/libfprint/validity/6_07f_lenovo_mis_qm.xpfwext ]]; then
    DATA_READY=1
fi
PAM_READY=0
if command -v authselect >/dev/null 2>&1 && authselect current 2>/dev/null | grep -q "with-fingerprint"; then
    PAM_READY=1
fi

ui_header "t480-libfprint-fingerprint — Installer (Fedora ${FEDORA_VER})"
printf "  %sTarget device:%s  Synaptics 06cb:009a (Metallica MIS)\n" "${C_DIM}" "${C_RESET}"
printf "  %sCurrent pkg:%s    %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

if [[ "$WAKE_FIXES_ONLY" -eq 1 ]]; then
    ui_plan "CLEAN"  "Remove any old or experimental udev/systemd wake overrides"
    ui_plan "WRITE"  "Install the 3 suspend/resume fixes:"
    ui_sub  "/etc/udev/rules.d/61-validity-no-persist.rules   (re-enumerate USB on wake)"
    ui_sub  "/usr/lib/systemd/system-sleep/fprintd-reset         (clear stale fprintd on wake)"
    ui_sub  "/etc/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
    ui_plan "RELOAD" "Reload systemd & udev, re-trigger 06cb:009a, and restart fprintd if running"
else
    if [[ "$SKIP_BUILD" -eq 0 ]]; then
        ui_plan "BUILD" "Download Fedora's libfprint source and build a patched RPM"
        ui_sub  "Adds Validity 06cb:009a driver (MR !626), T480 fixes, and fast probe"
        [[ "$INSTALL_DEPS" -eq 1 ]] && ui_sub "Installs RPM build dependencies via dnf builddep first"
    else
        ui_plan "USE"   "Use already-built RPM from ${TOPDIR}/RPMS/"
    fi
    ui_plan "PKG"   "Install patched libfprint + stock fprintd & fprintd-pam via dnf"
    if [[ "$SKIP_WAKE_FIXES" -eq 0 ]]; then
        ui_plan "RPM"   "Bundle S3 suspend/resume fixes inside the RPM (owned by dnf):"
        ui_sub  "/usr/lib/udev/rules.d/61-validity-no-persist.rules   (re-enumerate USB on wake)"
        ui_sub  "/usr/lib/systemd/system-sleep/fprintd-reset         (clear stale fprintd on wake)"
        ui_sub  "/usr/lib/systemd/system/fprintd.service.d/10-wait-usb.conf (wait for sensor after wake)"
    else
        ui_plan "SKIP"  "Skip S3 suspend/resume fixes (--no-wake-fixes)"
    fi
    if [[ "$PAM_READY" -eq 1 ]]; then
        ui_plan "PAM"   "PAM fingerprint login/sudo already enabled (authselect)"
    else
        ui_plan "PAM"   "Enable fingerprint auth for sudo & lock screen (authselect)"
    fi
    if [[ "$SKIP_VERSIONLOCK" -eq 0 ]]; then
        ui_plan "LOCK"  "Pin libfprint so 'dnf upgrade' won't overwrite the patched driver"
    else
        ui_plan "SKIP"  "Skip dnf versionlock (--no-versionlock)"
    fi
    if [[ "$SKIP_DATA" -eq 1 ]]; then
        ui_plan "SKIP"  "Skip Synaptics/Lenovo blob download (--skip-data)"
    elif [[ "$DATA_READY" -eq 1 ]]; then
        ui_plan "DATA"  "Firmware & crypto blobs already present in /usr/share/libfprint/validity/"
    else
        ui_plan "DATA"  "Download & SHA-verify Synaptics/Lenovo blobs -> /usr/share/libfprint/validity/"
    fi
    if [[ "$INIT_SENSOR" -eq 1 ]]; then
        ui_plan "GATE"  "Temporarily allow sensor flash writes to pair a fresh reader, then re-lock"
    else
        ui_plan "GATE"  "Keep sensor flash writes locked (preserves your existing pairing)"
    fi
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    printf "\n%sDry run complete — no changes made.%s\n" "${C_GREEN}" "${C_RESET}"
    exit 0
fi

if [[ "$ASSUME_YES" -eq 0 && -t 0 ]]; then
    printf "\n"
    read -r -p "${C_BOLD}Proceed with these changes? [y/N] ${C_RESET}" reply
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

# Calculate total active steps for clear progress tracking
STEP=0
if [[ "$WAKE_FIXES_ONLY" -eq 1 ]]; then
    TOTAL_STEPS=1
else
    TOTAL_STEPS=3 # pkg + pam/lock + data
    [[ "$SKIP_BUILD" -eq 0 ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
    [[ "$SKIP_WAKE_FIXES" -eq 0 ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
    [[ "$INIT_SENSOR" -eq 1 ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
fi

if [[ "$WAKE_FIXES_ONLY" -eq 0 ]]; then
    if [[ "$SKIP_BUILD" -eq 0 ]]; then
        STEP=$((STEP + 1))
        ui_step "$STEP" "$TOTAL_STEPS" "Building patched libfprint RPM"
        BUILD_ARGS=()
        [[ "$INSTALL_DEPS" -eq 1 ]] && BUILD_ARGS+=(--install-deps)
        [[ "$SKIP_WAKE_FIXES" -eq 1 ]] && BUILD_ARGS+=(--no-wake-fixes)
        "$ROOT_DIR/scripts/build-rpm.sh" "${BUILD_ARGS[@]}"
        ui_ok "RPM built successfully"
    fi

    ARCH="$(uname -m)"
    MAIN_RPM="$(find "$TOPDIR/RPMS/$ARCH" -maxdepth 1 -name "libfprint-[0-9]*.rpm" \
        ! -name "*-debug*" ! -name "*-devel*" ! -name "*-tests*" | head -n 1)"

    if [[ -z "$MAIN_RPM" || ! -f "$MAIN_RPM" ]]; then
        ui_err "Could not find built libfprint RPM in $TOPDIR/RPMS/$ARCH"
        exit 1
    fi

    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Installing $(basename "$MAIN_RPM") + fprintd"
    $SUDO "$DNF" versionlock delete libfprint 2>/dev/null || true

    NEW_NEVRA="$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$MAIN_RPM")"
    if rpm -q "$NEW_NEVRA" >/dev/null 2>&1; then
        $SUDO "$DNF" reinstall -y "$MAIN_RPM"
        $SUDO "$DNF" install -y fprintd fprintd-pam
    else
        $SUDO "$DNF" install -y --allow-downgrade "$MAIN_RPM" fprintd fprintd-pam
    fi
    ui_ok "Installed $NEW_NEVRA"
fi

if [[ "$SKIP_WAKE_FIXES" -eq 0 ]]; then
    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Applying S3 suspend/resume fixes"
    $SUDO rm -f \
        /etc/udev/rules.d/61-validity-wake.rules \
        /etc/systemd/system/fprintd.service.d/10-validity-wake.conf \
        /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf
    $SUDO rmdir --ignore-fail-on-non-empty \
        /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d 2>/dev/null || true

    if [[ "$WAKE_FIXES_ONLY" -eq 0 && -f /usr/lib/udev/rules.d/61-validity-no-persist.rules ]]; then
        $SUDO rm -f \
            /etc/udev/rules.d/61-validity-no-persist.rules \
            /etc/systemd/system/fprintd.service.d/10-wait-usb.conf
        $SUDO rmdir --ignore-fail-on-non-empty \
            /etc/systemd/system/fprintd.service.d 2>/dev/null || true
        ui_ok "Wake fixes active via RPM (/usr/lib/); removed legacy /etc/ overrides"
    else
        $SUDO install -Dm0644 "$ROOT_DIR/system/61-validity-no-persist.rules" \
            /etc/udev/rules.d/61-validity-no-persist.rules
        $SUDO install -Dm0755 "$ROOT_DIR/system/fprintd-reset" \
            /usr/lib/systemd/system-sleep/fprintd-reset
        $SUDO install -Dm0644 "$ROOT_DIR/system/10-wait-usb.conf" \
            /etc/systemd/system/fprintd.service.d/10-wait-usb.conf
        ui_ok "Installed wake fixes into /etc/ and /usr/lib/systemd/system-sleep/"
    fi

    $SUDO systemctl daemon-reload
    $SUDO udevadm control --reload
    $SUDO udevadm trigger --settle --subsystem-match=usb \
        --attr-match=idVendor=06cb --attr-match=idProduct=009a || true
    $SUDO systemctl try-restart fprintd.service 2>/dev/null || true

    if [[ "$WAKE_FIXES_ONLY" -eq 1 ]]; then
        ui_header "Done"
        ui_ok "S3 wake fixes updated."
        exit 0
    fi
fi

STEP=$((STEP + 1))
ui_step "$STEP" "$TOTAL_STEPS" "Configuring PAM & package lock"
if command -v authselect >/dev/null 2>&1; then
    if ! authselect current 2>/dev/null | grep -q "with-fingerprint"; then
        $SUDO authselect enable-feature with-fingerprint
        ui_ok "Enabled PAM 'with-fingerprint' via authselect"
    else
        ui_skip "authselect 'with-fingerprint' already enabled"
    fi
fi

if [[ "$SKIP_VERSIONLOCK" -eq 0 ]]; then
    if $SUDO "$DNF" versionlock add libfprint >/dev/null 2>&1; then
        ui_ok "Pinned libfprint with dnf versionlock"
    else
        ui_warn "versionlock failed (ensure dnf5-plugins is installed)"
    fi
else
    ui_skip "dnf versionlock (--no-versionlock)"
fi

STEP=$((STEP + 1))
ui_step "$STEP" "$TOTAL_STEPS" "Checking validity runtime data"
if [[ "$SKIP_DATA" -eq 1 ]]; then
    ui_skip "Data extraction (--skip-data)"
elif [[ "$DATA_READY" -eq 1 ]]; then
    ui_skip "/usr/share/libfprint/validity/ already populated"
else
    if ! command -v innoextract >/dev/null 2>&1; then
        ui_ok "Installing innoextract to unpack Lenovo firmware extension..."
        $SUDO "$DNF" install -y innoextract
    fi
    $SUDO python3 "$ROOT_DIR/scripts/extract-validity-data.py" --fetch --fetch-firmware
    ui_ok "Populated and verified /usr/share/libfprint/validity/"
fi

if [[ "$INIT_SENSOR" -eq 1 ]]; then
    STEP=$((STEP + 1))
    ui_step "$STEP" "$TOTAL_STEPS" "Initializing fresh sensor (temporary flash-write gate)"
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
    ui_ok "Sensor initialized and flash-write gate re-locked"
    exit 0
fi

ui_header "Installation Complete"
printf "  %sInstalled:%s  %s\n" "${C_DIM}" "${C_RESET}" "$(rpm -q libfprint 2>/dev/null || echo "unknown")"
printf "  %sVerify:%s     fprintd-list \"\$USER\" && fprintd-enroll\n" "${C_DIM}" "${C_RESET}"
printf "  %sRollback:%s   ./uninstall.sh\n\n" "${C_DIM}" "${C_RESET}"
