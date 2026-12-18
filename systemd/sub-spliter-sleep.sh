#!/usr/bin/env bash
# /usr/lib/systemd/system-sleep/sub-spliter
# Coordinates clean audio teardown + relay OFF before sleep,
# and relay ON + crossover restart after resume.

set -u

ACTION="${1:-}"
RELAY_BIN="/usr/local/bin/sub-relay"

run_for_active_users() {
    local subcmd="$1"
    local runtime_dir uid user

    for runtime_dir in /run/user/*; do
        [[ -d "$runtime_dir" && -S "$runtime_dir/bus" ]] || continue
        uid="$(basename "$runtime_dir")"
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        (( uid >= 1000 )) || continue

        user="$(id -nu "$uid" 2>/dev/null || true)"
        [[ -n "$user" ]] || continue

        case "$subcmd" in
            stop)
                if su -s /bin/bash "$user" -c \
                    "XDG_RUNTIME_DIR='$runtime_dir' DBUS_SESSION_BUS_ADDRESS='unix:path=$runtime_dir/bus' systemctl --user is-active --quiet sub-spliter.service"; then
                    su -s /bin/bash "$user" -c \
                        "XDG_RUNTIME_DIR='$runtime_dir' DBUS_SESSION_BUS_ADDRESS='unix:path=$runtime_dir/bus' systemctl --user stop sub-spliter.service" || true
                fi
                ;;
            start)
                if su -s /bin/bash "$user" -c \
                    "XDG_RUNTIME_DIR='$runtime_dir' DBUS_SESSION_BUS_ADDRESS='unix:path=$runtime_dir/bus' systemctl --user is-enabled --quiet sub-spliter.service"; then
                    su -s /bin/bash "$user" -c \
                        "XDG_RUNTIME_DIR='$runtime_dir' DBUS_SESSION_BUS_ADDRESS='unix:path=$runtime_dir/bus' systemctl --user start --no-block sub-spliter.service" || true
                fi
                ;;
        esac
    done
}

case "$ACTION" in
    pre)
        # 1. Stop user crossover cleanly (mutes sub, unloads modules, turns relay off)
        run_for_active_users stop
        # 2. Guarantee relay is OFF even if no user session was active
        if [[ -x "$RELAY_BIN" ]]; then
            "$RELAY_BIN" pre || true
        fi
        ;;
    post)
        # 1. Power relay back ON (waits safely for USB char device to re-enumerate)
        if [[ -x "$RELAY_BIN" ]]; then
            "$RELAY_BIN" post || true
        fi
        # 2. Restart user crossover service (waits for Focusrite + AUX sinks)
        run_for_active_users start
        ;;
esac

exit 0
