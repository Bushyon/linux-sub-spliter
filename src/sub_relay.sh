#!/usr/bin/env bash
# sub_relay.sh - Safe controller for CH340 / LCUS-1 USB Serial Relay
# Usage: sub-relay {on|start|post|off|stop|pre|status} [--wait SECONDS]

set -euo pipefail

# Load system then user config if present (safe under set -u when HOME is unset in systemd)
CFG_FILES=("/etc/sub-spliter/config.conf")
if [[ -n "${XDG_CONFIG_HOME:-}" ]]; then
    CFG_FILES+=("$XDG_CONFIG_HOME/sub-spliter/config.conf")
elif [[ -n "${HOME:-}" ]]; then
    CFG_FILES+=("$HOME/.config/sub-spliter/config.conf")
fi

for cfg in "${CFG_FILES[@]}"; do
    if [[ -r "$cfg" ]]; then
        # shellcheck disable=SC1090
        source "$cfg"
    fi
done

RELAY_PORT="${RELAY_PORT:-auto}"
RELAY_WAIT_TIMEOUT="${RELAY_WAIT_TIMEOUT:-8}"

ACTION="${1:-status}"
shift || true

WAIT_SECS=0
if [[ "$ACTION" == "on" || "$ACTION" == "start" || "$ACTION" == "post" ]]; then
    WAIT_SECS="$RELAY_WAIT_TIMEOUT"
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --wait)
            WAIT_SECS="${2:-0}"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

find_relay_port() {
    local candidates=()

    if [[ -n "$RELAY_PORT" && "$RELAY_PORT" != "auto" ]]; then
        candidates+=("$RELAY_PORT")
    fi

    candidates+=("/dev/usb-sub-relay")

    # Match CH340 / QinHeng by-id symlinks
    local by_id
    for by_id in /dev/serial/by-id/usb-1a86_* /dev/serial/by-id/*CH340*; do
        if [[ -e "$by_id" ]]; then
            candidates+=("$by_id")
        fi
    done

    candidates+=("/dev/ttyUSB0")

    local p
    for p in "${candidates[@]}"; do
        # CRITICAL: -c ensures it is a real character device, never a regular file
        if [[ -c "$p" ]]; then
            printf '%s\n' "$p"
            return 0
        fi
    done

    return 1
}

wait_for_port() {
    local max_wait="$1"
    local elapsed=0
    local port=""

    while true; do
        if port="$(find_relay_port)"; then
            printf '%s\n' "$port"
            return 0
        fi
        if (( elapsed >= max_wait )); then
            return 1
        fi
        sleep 0.5
        elapsed=$((elapsed + 1))
    done
}

send_relay_cmd() {
    local port="$1"
    local hex_payload="$2"

    if [[ ! -c "$port" ]]; then
        echo "[sub-relay] Refusing to write: $port is not a character device." >&2
        return 1
    fi

    if [[ ! -w "$port" ]]; then
        echo "[sub-relay] Permission denied writing to $port (is user in 'dialout' group?)." >&2
        return 1
    fi

    stty -F "$port" 9600 cs8 -cstopb -parenb raw -echo 2>/dev/null || true
    printf '%b' "$hex_payload" > "$port"
}

case "$ACTION" in
    on|start|post)
        if PORT="$(wait_for_port "$((WAIT_SECS * 2))")"; then
            send_relay_cmd "$PORT" '\xA0\x01\x01\xA2'
            echo "[sub-relay] Relay ON (COM-NC) via $PORT"
        else
            echo "[sub-relay] Warning: USB relay character device not found after ${WAIT_SECS}s." >&2
            exit 0
        fi
        ;;
    off|stop|pre)
        if PORT="$(find_relay_port)"; then
            send_relay_cmd "$PORT" '\xA0\x01\x00\xA1'
            echo "[sub-relay] Relay OFF (COM-NO) via $PORT"
        else
            echo "[sub-relay] Info: USB relay not present; skipping OFF." >&2
            exit 0
        fi
        ;;
    status)
        if PORT="$(find_relay_port)"; then
            echo "[sub-relay] Detected character device: $PORT -> $(readlink -f "$PORT")"
        else
            echo "[sub-relay] No USB relay character device found."
            exit 1
        fi
        ;;
    *)
        echo "Usage: $0 {on|start|post|off|stop|pre|status} [--wait SECONDS]" >&2
        exit 2
        ;;
esac
