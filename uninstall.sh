#!/usr/bin/env bash
# Clean uninstaller for linux-sub-spliter
# Usage: ./uninstall.sh [--purge]

set -euo pipefail

PURGE=false
[[ "${1:-}" == "--purge" ]] && PURGE=true

if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    TARGET_USER="$SUDO_USER"
else
    TARGET_USER="$(id -un)"
fi
TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
RUNTIME_DIR="/run/user/$TARGET_UID"

if [[ "$EUID" -eq 0 ]]; then
    SUDO=""
else
    SUDO="sudo"
fi

echo "[uninstall] Stopping and disabling user service..."
if [[ -S "$RUNTIME_DIR/bus" ]]; then
    if [[ "$EUID" -eq 0 && "$TARGET_USER" != "root" ]]; then
        su -s /bin/bash "$TARGET_USER" -c \
            "XDG_RUNTIME_DIR='$RUNTIME_DIR' DBUS_SESSION_BUS_ADDRESS='unix:path=$RUNTIME_DIR/bus' systemctl --user disable --now sub-spliter.service" || true
    else
        systemctl --user disable --now sub-spliter.service || true
    fi
fi

echo "[uninstall] Stopping and disabling system service..."
$SUDO systemctl disable --now sub-relay.service 2>/dev/null || true

echo "[uninstall] Removing installed files..."
rm -f "$TARGET_HOME/.config/systemd/user/sub-spliter.service"
$SUDO rm -f /etc/systemd/system/sub-relay.service
$SUDO rm -f /usr/lib/systemd/system-sleep/sub-spliter
$SUDO rm -f /etc/udev/rules.d/99-usb-sub-relay.rules
$SUDO rm -f /usr/local/bin/sub-spliter
$SUDO rm -f /usr/local/bin/sub-relay

$SUDO systemctl daemon-reload
$SUDO udevadm control --reload-rules

if [[ "$PURGE" == true ]]; then
    echo "[uninstall] Purging config files..."
    rm -rf "$TARGET_HOME/.config/sub-spliter"
    $SUDO rm -rf /etc/sub-spliter
fi

echo "[uninstall] Done."
