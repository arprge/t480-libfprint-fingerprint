#!/usr/bin/bash
set -euo pipefail

# Clear legacy on-chip fingerprint DB slots without touching TLS sensor pairing,
# and remove fprintd's local print index for the target user.
#
# Usage: sudo ./tools/clear-db.sh [username]

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET_USER="${1:-${SUDO_USER:-$USER}}"
BIN="$SCRIPT_DIR/clean-chip-prints"

if [[ ! -x "$BIN" ]]; then
    if ! pkg-config --exists libfprint-2 2>/dev/null; then
        echo "Error: libfprint-2 development headers not found (install libfprint-devel first)." >&2
        exit 1
    fi
    echo "==> Compiling clean-chip-prints..."
    # shellcheck disable=SC2046
    cc -O2 -Wall -Wextra "$SCRIPT_DIR/clean-chip-prints.c" \
        $(pkg-config --cflags --libs libfprint-2) -o "$BIN"
fi

echo "==> Stopping fprintd..."
systemctl stop fprintd.service 2>/dev/null || true

echo "==> Clearing on-chip DB storage (TLS pairing is preserved)..."
LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1 "$BIN" --clear-storage

if [[ -n "$TARGET_USER" && -d "/var/lib/fprint/$TARGET_USER" ]]; then
    echo "==> Removing /var/lib/fprint/$TARGET_USER..."
    rm -rf "/var/lib/fprint/$TARGET_USER"
fi

echo "==> Done. Re-enroll with: fprintd-enroll"
