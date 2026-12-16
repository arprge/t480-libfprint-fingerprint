# Shared AerynOS helpers for boulder and moss scripts.
# Sourced by install.sh, uninstall.sh, scripts/build-stone.sh, and scripts/build-data-stone.sh.

run_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo -- "$@"
    fi
}

parse_os_release_field() {
    local file="$1"
    local key="$2"
    local line=""
    local val=""
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "${key}="*)
                val="${line#*=}"
                val="${val#\"}"
                val="${val%\"}"
                val="${val#\'}"
                val="${val%\'}"
                printf '%s\n' "$val"
                return 0
                ;;
        esac
    done < "$file"
}

moss_installed_pkg() {
    local pkg_name="$1"
    command -v moss >/dev/null 2>&1 || return 0
    moss pkg list --installed 2>/dev/null | python3 -c '
import re, sys

target = sys.argv[1]
ansi_re = re.compile(r"\x1b\[[0-9;]*m")
for raw in sys.stdin:
    line = ansi_re.sub("", raw).strip()
    parts = line.split()
    if len(parts) >= 2 and parts[0] == target:
        print(f"{target}-{parts[1]}")
        break
' "$pkg_name" || true
}

moss_installed_release() {
    local pkg_name="$1"
    local required_substr="${2:-}"
    command -v moss >/dev/null 2>&1 || return 0
    moss pkg list --installed 2>/dev/null | python3 -c '
import re, sys

target, req = sys.argv[1], sys.argv[2]
ansi_re = re.compile(r"\x1b\[[0-9;]*m")
for raw in sys.stdin:
    line = ansi_re.sub("", raw).strip()
    parts = line.split()
    if len(parts) >= 2 and parts[0] == target and "-" in parts[1]:
        ver, rel = parts[1].rsplit("-", 1)
        if rel.isdigit() and (not req or req in ver):
            print(rel)
        break
' "$pkg_name" "$required_substr" || true
}

detect_aerynos_stream() {
    local explicit="${1:-}"
    if [[ -n "$explicit" ]]; then
        printf '%s\n' "$explicit"
        return 0
    fi
    if command -v moss >/dev/null 2>&1; then
        local repos=""
        repos="$(moss repo list 2>/dev/null | sed -E 's/\x1b\[[0-9;]*m//g' || true)"
        if printf '%s\n' "$repos" | grep -Eq '^[[:space:]]*-[[:space:]]+volatile([[:space:]]|=|$)' && \
           ! printf '%s\n' "$repos" | grep -Eq '^[[:space:]]*-[[:space:]]+volatile.*disabled'; then
            printf 'volatile\n'
            return 0
        fi
    fi
    printf 'unstable\n'
}

user_has_subids() {
    python3 - <<'PY'
import os, pwd

uid = os.getuid()
user = pwd.getpwuid(uid).pw_name

def has_enough(path: str) -> bool:
    if not os.path.isfile(path):
        return False
    total = 0
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            parts = line.strip().split(":")
            if len(parts) < 3:
                continue
            ident, _, count_s = parts[:3]
            if ident == user or ident == str(uid):
                try:
                    total += int(count_s)
                except ValueError:
                    pass
    return total >= 1000

raise SystemExit(0 if (has_enough("/etc/subuid") and has_enough("/etc/subgid")) else 1)
PY
}

write_boulder_profile() {
    local cfg_dir="$1"
    local target_stream="$2"
    mkdir -p "$cfg_dir/profile.d"
    cat > "$cfg_dir/profile.d/t480-build.kdl" <<EOF
t480-build {
  repositories {
    upstream {
      description "aerynOS ${target_stream} stream (CDN)"
      base-uri "https://cdn.aerynos.dev/"
      channel "main"
      version "stream/${target_stream}"
      arch "x86_64"
      priority 0
    }
  }
}
EOF
}

run_boulder() {
    local cfg_dir="$1"
    shift
    local boulder_bin=""
    local -a cmd=()

    boulder_bin="$(command -v boulder)"
    cmd=("$boulder_bin" --config-dir "$cfg_dir")
    if [[ -n "${BOULDER_DATA_DIR:-}" ]]; then
        cmd+=(--data-dir "$BOULDER_DATA_DIR")
    fi
    if [[ -n "${BOULDER_CACHE_DIR:-}" ]]; then
        cmd+=(--cache-dir "$BOULDER_CACHE_DIR")
    fi
    if [[ -n "${BOULDER_MOSS_ROOT:-}" ]]; then
        cmd+=(--moss-root "$BOULDER_MOSS_ROOT")
    fi
    cmd+=("$@")

    if (( EUID == 0 )) || user_has_subids; then
        "${cmd[@]}"
    else
        echo "==> Rootless subuid/subgid range (<1000) not configured; running boulder via sudo..."
        run_root "${cmd[@]}"
    fi
}
