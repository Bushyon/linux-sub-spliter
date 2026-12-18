#!/usr/bin/env bash
# All-in-one installer for linux-sub-spliter
# Usage: ./install.sh [--yes] [--no-start]

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTO_YES=false
NO_START=false

for arg in "$@"; do
    case "$arg" in
        -y|--yes) AUTO_YES=true ;;
        --no-start) NO_START=true ;;
        -h|--help)
            echo "Usage: $0 [--yes] [--no-start]"
            echo "  --yes, -y    Non-interactive install with auto-detected defaults"
            echo "  --no-start   Install and enable services without starting them now"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

# Determine target non-root user (supports running directly or via sudo)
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

log()  { printf '\033[1;34m[install]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[  ok   ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[ warn  ]\033[0m %s\n' "$*"; }

run_as_user() {
    if [[ "$EUID" -eq 0 && "$TARGET_USER" != "root" ]]; then
        su -s /bin/bash "$TARGET_USER" -c \
            "XDG_RUNTIME_DIR='$RUNTIME_DIR' DBUS_SESSION_BUS_ADDRESS='unix:path=$RUNTIME_DIR/bus' $*"
    else
        XDG_RUNTIME_DIR="$RUNTIME_DIR" DBUS_SESSION_BUS_ADDRESS="unix:path=$RUNTIME_DIR/bus" bash -c "$*"
    fi
}

install_dependencies() {
    local need_ladspa=true
    if [[ -f /usr/lib64/ladspa/butterworth_1902.so || -f /usr/lib/ladspa/butterworth_1902.so ]]; then
        need_ladspa=false
    fi

    local need_pactl=false
    command -v pactl >/dev/null 2>&1 || need_pactl=true

    local need_python=false
    command -v python3 >/dev/null 2>&1 || need_python=true

    if [[ "$need_ladspa" == false && "$need_pactl" == false && "$need_python" == false ]]; then
        ok "All system dependencies already installed (butterworth_1902, pactl, python3)."
        return
    fi

    log "Installing missing system dependencies..."
    if command -v dnf >/dev/null 2>&1; then
        $SUDO dnf install -y ladspa-swh-plugins pulseaudio-utils python3
    elif command -v apt-get >/dev/null 2>&1; then
        $SUDO apt-get update
        $SUDO apt-get install -y swh-plugins pulseaudio-utils python3
    elif command -v pacman >/dev/null 2>&1; then
        $SUDO pacman -Sy --noconfirm --needed swh-plugins libpulse python
    elif command -v zypper >/dev/null 2>&1; then
        $SUDO zypper install -y swh-plugins pulseaudio-utils python3
    else
        warn "Unsupported package manager. Please install swh-plugins (butterworth_1902), pactl, and python3 manually."
    fi
}

migrate_legacy() {
    if systemctl list-unit-files 2>/dev/null | grep -q '^relay-running\.service'; then
        log "Migrating legacy relay-running.service..."
        $SUDO systemctl disable --now relay-running.service 2>/dev/null || true
        $SUDO rm -f /etc/systemd/system/relay-running.service
    fi
    if [[ -f /usr/lib/systemd/system-sleep/usb-relay ]]; then
        log "Removing legacy /usr/lib/systemd/system-sleep/usb-relay..."
        $SUDO rm -f /usr/lib/systemd/system-sleep/usb-relay
    fi
    if [[ -f /usr/local/bin/usb-relay ]]; then
        log "Removing legacy /usr/local/bin/usb-relay..."
        $SUDO rm -f /usr/local/bin/usb-relay
    fi
    # Clean up accidental regular file at /dev/ttyUSB0 caused by old sleep hook
    if [[ -f /dev/ttyUSB0 && ! -c /dev/ttyUSB0 ]]; then
        warn "Found bogus regular file at /dev/ttyUSB0 (not a char device); removing and re-triggering udev..."
        $SUDO rm -f /dev/ttyUSB0
    fi
}

configure_user_config() {
    local cfg_dir="$TARGET_HOME/.config/sub-spliter"
    local cfg_file="$cfg_dir/config.conf"
    mkdir -p "$cfg_dir"

    if [[ -f "$cfg_file" ]]; then
        if [[ "$AUTO_YES" == false && -t 0 ]]; then
            read -r -p "Config already exists at $cfg_file. Reconfigure? (y/N): " reconf
            if [[ ! "$reconf" =~ ^[Yy]$ ]]; then
                ok "Existing user config kept at $cfg_file"
                return
            fi
        else
            ok "Existing user config kept at $cfg_file"
            return
        fi
    fi

    cp "$REPO_DIR/config/sub-spliter.conf.example" "$cfg_file"

    if [[ "$AUTO_YES" == false && -t 0 ]]; then
        echo
        log "Available PipeWire/PulseAudio output sinks:"
        local sinks_out
        sinks_out="$(run_as_user "pactl list sinks short" 2>/dev/null | grep -Ev '\b(xover_master|sub_lowpass|main_highpass)\b' || true)"
        if [[ -n "$sinks_out" ]]; then
            echo "$sinks_out" | nl -w2 -s') '
            echo
            read -r -p "Main speaker sink (number, name, or pattern) [Focusrite]: " input_main
            read -r -p "Subwoofer sink (number, name, or pattern) [pci-.*(pro-output|analog-stereo)]: " input_sub
            read -r -p "Crossover frequency in Hz [80]: " input_hz
            read -r -p "High-pass filter on Main speakers? (true/false) [true]: " input_hp

            if [[ "$input_main" =~ ^[0-9]+$ ]]; then
                input_main="$(echo "$sinks_out" | sed -n "${input_main}p" | awk '{print $2}')"
            fi
            if [[ "$input_sub" =~ ^[0-9]+$ ]]; then
                input_sub="$(echo "$sinks_out" | sed -n "${input_sub}p" | awk '{print $2}')"
            fi

            [[ -n "$input_main" ]] && sed -i "s|^MAIN_SINK=.*|MAIN_SINK=\"$input_main\"|" "$cfg_file"
            [[ -n "$input_sub" ]]  && sed -i "s|^SUB_SINK=.*|SUB_SINK=\"$input_sub\"|" "$cfg_file"
            [[ -n "$input_hz" ]]   && sed -i "s|^CROSSOVER_HZ=.*|CROSSOVER_HZ=$input_hz|" "$cfg_file"
            [[ -n "$input_hp" ]]   && sed -i "s|^HIGHPASS_MAIN=.*|HIGHPASS_MAIN=$input_hp|" "$cfg_file"
        fi
    fi

    if [[ "$EUID" -eq 0 && "$TARGET_USER" != "root" ]]; then
        chown -R "$TARGET_USER:$TARGET_USER" "$cfg_dir"
    fi
    ok "Created config at $cfg_file"
}

main() {
    log "Installing linux-sub-spliter for user '$TARGET_USER'..."

    install_dependencies
    migrate_legacy

    log "Installing binaries to /usr/local/bin..."
    $SUDO install -m 0755 "$REPO_DIR/src/sub_relay.sh" /usr/local/bin/sub-relay
    $SUDO install -m 0755 "$REPO_DIR/src/sub_spliter.py" /usr/local/bin/sub-spliter

    log "Installing udev rule for persistent /dev/usb-sub-relay..."
    $SUDO install -m 0644 "$REPO_DIR/systemd/99-usb-sub-relay.rules" /etc/udev/rules.d/99-usb-sub-relay.rules
    $SUDO udevadm control --reload-rules
    $SUDO udevadm trigger --subsystem-match=tty --attr-match=idVendor=1a86 || true

    # Ensure user is in dialout group for passwordless USB relay access
    if ! id -nG "$TARGET_USER" | grep -qw dialout; then
        log "Adding $TARGET_USER to 'dialout' group..."
        $SUDO usermod -aG dialout "$TARGET_USER"
        warn "Group change takes effect on next login (or new shell)."
    fi

    log "Installing systemd system service and sleep hook..."
    $SUDO install -m 0644 "$REPO_DIR/systemd/sub-relay.service" /etc/systemd/system/sub-relay.service
    $SUDO install -m 0755 "$REPO_DIR/systemd/sub-spliter-sleep.sh" /usr/lib/systemd/system-sleep/sub-spliter
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable sub-relay.service

    log "Installing systemd user service..."
    local user_systemd_dir="$TARGET_HOME/.config/systemd/user"
    mkdir -p "$user_systemd_dir"
    install -m 0644 "$REPO_DIR/systemd/sub-spliter.service" "$user_systemd_dir/sub-spliter.service"
    if [[ "$EUID" -eq 0 && "$TARGET_USER" != "root" ]]; then
        chown -R "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/.config/systemd"
    fi

    configure_user_config

    if [[ -S "$RUNTIME_DIR/bus" ]]; then
        run_as_user "systemctl --user daemon-reload"
        run_as_user "systemctl --user enable sub-spliter.service"
    else
        warn "No active user D-Bus session found; run 'systemctl --user enable --now sub-spliter.service' after login."
    fi

    if [[ "$NO_START" == false ]]; then
        log "Starting services..."
        $SUDO systemctl restart sub-relay.service || warn "sub-relay.service start returned non-zero"
        if [[ -S "$RUNTIME_DIR/bus" ]]; then
            run_as_user "systemctl --user restart sub-spliter.service"
        fi
    fi

    echo
    ok "linux-sub-spliter installation complete!"
    echo "  Config : $TARGET_HOME/.config/sub-spliter/config.conf"
    echo "  Status : systemctl --user status sub-spliter.service"
    echo "  Logs   : journalctl --user -u sub-spliter.service -f"
    echo "  Relay  : sub-relay status"
}

main
