#!/usr/bin/bash
set -euo pipefail

# Extract/verify Synaptics/Lenovo validity runtime blobs and package them into
# a local libfprint-validity-data .stone package so /usr/share/libfprint/validity/
# persists across AerynOS moss atomic /usr swaps.

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOPDIR="${STONEBUILD_TOPDIR:-$ROOT_DIR/stonebuild}"

# shellcheck source=scripts/lib-aerynos.sh
source "$ROOT_DIR/scripts/lib-aerynos.sh"

DATA_DIR=""
OUT_DIR=""
STREAM=""
EXPLICIT_RELEASE=""
NO_FETCH=0
WORK_DIR=""

readonly -a BLOB_RELPATHS=(
    "06cb_009a/db_write_enable.bin"
    "06cb_009a/init.bin"
    "06cb_009a/init_clean_slate.bin"
    "06cb_009a/reset.bin"
    "6_07f_lenovo_mis_qm.xpfwext"
    "ca_pubkey.bin"
    "fw_pubkey_x.bin"
    "fw_pubkey_y.bin"
    "gwk_sign.bin"
    "partition_sig_0090.bin"
    "partition_sig_standard.bin"
    "tls_password.bin"
)

usage() {
    cat <<EOF
Usage: ${0##*/} [OPTIONS]

Options:
  --data-dir DIR    Use/populate a specific blob dir (default: ephemeral temp dir)
  --output DIR      Output dir for built .stone package (default: stonebuild/data-out)
  --stream STREAM   AerynOS stream for buildroot (unstable or volatile; auto-detected)
  --release N       Override integer release number in stone.yaml
  --no-fetch        Fail if verified blobs are missing instead of downloading them
  -h, --help        Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --data-dir)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: --data-dir requires a directory path." >&2
                    exit 1
                fi
                DATA_DIR="$2"
                shift 2
                ;;
            --output)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: --output requires a directory path." >&2
                    exit 1
                fi
                OUT_DIR="$2"
                shift 2
                ;;
            --stream)
                if [[ $# -lt 2 || ( "$2" != "unstable" && "$2" != "volatile" ) ]]; then
                    echo "Error: --stream must be 'unstable' or 'volatile'." >&2
                    exit 1
                fi
                STREAM="$2"
                shift 2
                ;;
            --release)
                if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Error: --release requires a positive integer." >&2
                    exit 1
                fi
                EXPLICIT_RELEASE="$2"
                shift 2
                ;;
            --no-fetch) NO_FETCH=1; shift ;;
            -h|--help)  usage; exit 0 ;;
            *)
                echo "Unknown option: $1" >&2
                usage >&2
                exit 1
                ;;
        esac
    done
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
}

dir_is_writable_target() {
    local target="$1"
    local probe="$target"
    while [[ ! -e "$probe" && "$probe" != "/" ]]; do
        probe="$(dirname "$probe")"
    done
    [[ -w "$probe" ]]
}

main() {
    local rel=""
    local cur_release=""
    local target_release=1
    local target_stream=""
    local blob_src=""

    parse_args "$@"

    for cmd in boulder python3; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "Error: required tool '$cmd' not found." >&2
            exit 1
        fi
    done

    if [[ -z "$OUT_DIR" ]]; then
        OUT_DIR="$TOPDIR/data-out"
    fi
    rm -rf "$OUT_DIR"
    mkdir -p "$OUT_DIR"
    OUT_DIR="$(cd -- "$OUT_DIR" && pwd -P)"

    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    blob_src="${DATA_DIR:-$WORK_DIR/blobs}"

    if ! python3 "$ROOT_DIR/scripts/extract-validity-data.py" --verify --output "$blob_src" >/dev/null 2>&1; then
        if (( NO_FETCH )); then
            echo "Error: verified validity blobs not found in $blob_src (--no-fetch specified)." >&2
            exit 1
        fi
        echo "==> Fetching and verifying validity blobs..."
        if dir_is_writable_target "$blob_src"; then
            python3 "$ROOT_DIR/scripts/extract-validity-data.py" --fetch --fetch-firmware --output "$blob_src"
        else
            run_root python3 "$ROOT_DIR/scripts/extract-validity-data.py" --fetch --fetch-firmware --output "$blob_src"
        fi
        python3 "$ROOT_DIR/scripts/extract-validity-data.py" --verify --output "$blob_src" >/dev/null
    else
        echo "==> Using verified validity blobs from ${blob_src}"
    fi

    if [[ -n "$EXPLICIT_RELEASE" ]]; then
        target_release="$EXPLICIT_RELEASE"
    else
        cur_release="$(moss_installed_release libfprint-validity-data)"
        if [[ -n "$cur_release" && "$cur_release" -ge 1 ]]; then
            target_release=$(( cur_release + 1 ))
        fi
    fi

    mkdir -p "$WORK_DIR/recipe/pkg/06cb_009a" "$WORK_DIR/boulder-config/profile.d"
    for rel in "${BLOB_RELPATHS[@]}"; do
        cp -f "$blob_src/$rel" "$WORK_DIR/recipe/pkg/$rel"
    done

    cat > "$WORK_DIR/recipe/stone.yaml" <<EOF
name        : libfprint-validity-data
version     : "1.0.0"
release     : ${target_release}
homepage    : https://github.com/arprge/t480-libfprint-fingerprint
summary     : Runtime firmware and data blobs for Validity 06cb:009a
description : |
    Locally extracted and verified Synaptics/Lenovo runtime blobs required by
    libfprint's validity driver on ThinkPad T480-era hardware.
license     : Distributable
debug       : false
strip       : false
install     : |
EOF
    for rel in "${BLOB_RELPATHS[@]}"; do
        printf '    %%install_file %%(pkgdir)/%s %%(installroot)/usr/share/libfprint/validity/%s\n' "$rel" "$rel" >> "$WORK_DIR/recipe/stone.yaml"
    done

    target_stream="$(detect_aerynos_stream "$STREAM")"
    write_boulder_profile "$WORK_DIR/boulder-config" "$target_stream"

    echo "==> Building libfprint-validity-data .stone (release ${target_release}, stream: ${target_stream})..."
    run_boulder "$WORK_DIR/boulder-config" build --cleanup -u -p t480-build -o "$OUT_DIR" "$WORK_DIR/recipe/stone.yaml"
    if (( EUID != 0 )) && ! user_has_subids; then
        run_root chown -R "$(id -u):$(id -g)" "$OUT_DIR"
    fi

    echo "==> Built data .stone package:"
    find "$OUT_DIR" -maxdepth 1 -name 'libfprint-validity-data-*.stone' -ls
}

main "$@"
