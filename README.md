# linux-sub-spliter

Native PipeWire/PulseAudio 2-way subwoofer crossover & audio mirror for Linux with coordinated **USB serial relay** power control (CH340 / LCUS-1).

Designed to automatically power on a subwoofer via a USB relay, split/mirror audio between your **main interface** (e.g. Focusrite Scarlett) and a **subwoofer on the PC AUX output**, and cleanly mute + power off on **sleep, hibernate, and shutdown** without speaker pops.

## Features & Improvements

- **Parallel LADSPA Routing (Zero Python DSP Overhead):** Uses a single virtual master sink (`xover_master`) feeding both outputs in parallel via native `butterworth_1902` LADSPA filters. Controlling volume on `Subwoofer_Main_Crossover` adjusts Focusrite + Subwoofer together.
- **Zero External Python Dependencies:** Runs on Python 3 standard library + `pactl` + `swh-plugins` — no `venv`, `numpy`, `scipy`, or `pyaudio` needed.
- **Anti-Pop / Anti-Thump Sequencing:**
  - **Startup / Wake:** Mutes sub → powers USB relay ON → waits for amp stabilization → loads crossover → unmutes sub.
  - **Shutdown / Sleep:** Mutes sub → restores default sink to Focusrite & moves streams back → unloads crossover → waits briefly → cuts relay power.
- **Safe USB Relay Handling:**
  - Uses a persistent `udev` symlink (`/dev/usb-sub-relay`) with `dialout` group permissions.
  - Always verifies character device (`[[ -c "$PORT" ]]`) and waits for USB re-enumeration on wake from sleep (preventing bogus regular files at `/dev/ttyUSB0`).
- **Auto-Detecting Sink Matching:** Match devices by exact name or regex/substring (e.g. `Focusrite` and `pci-.*(pro-output|analog-stereo)`), surviving fresh OS installs and USB port changes.
- **Optional High-Pass on Mains:** Set `HIGHPASS_MAIN=true` for a true 2-way crossover or `HIGHPASS_MAIN=false` to keep Focusrite full-range while mirroring lows to the sub.
- **All-in-One Installer:** Automatically installs LADSPA plugins (`dnf` / `apt` / `pacman` / `zypper`), udev rules, systemd system/user services, and sleep/resume hooks.

## Signal Flow

```text
All Apps ──► [xover_master] (Default Sink — Unified Master Volume)
                   │
                   ├──► loopback (SUB_LATENCY_MS)  ──► [sub_lowpass] (LADSPA buttlow_iir)  ──► PC AUX (Subwoofer)
                   │                                                                                ▲
                   │                                                                     [USB Relay Power]
                   │
                   └──► loopback (MAIN_LATENCY_MS) ──► [main_highpass] (optional LADSPA)   ──► Focusrite Scarlett
```

## Quick All-in-One Install

```bash
git clone https://github.com/Bushyon/linux-sub-spliter.git
cd linux-sub-spliter
./install.sh
```

For unattended installs on a fresh machine (uses auto-detected defaults):

```bash
./install.sh --yes
```

## Configuration

Edit `~/.config/sub-spliter/config.conf` (created automatically by `install.sh`):

```bash
MAIN_SINK="Focusrite"
SUB_SINK="pci-.*(pro-output|analog-stereo)"

CROSSOVER_HZ=80
RESONANCE=0.65
HIGHPASS_MAIN=true
SUB_MONO=true

SUB_LATENCY_MS=10
MAIN_LATENCY_MS=10

SUB_VOLUME="100%"
MAIN_VOLUME="-7.7dB 0dB"

ENABLE_RELAY=true
RELAY_PORT="auto"
RELAY_ON_DELAY=0.8
RELAY_OFF_DELAY=0.3
```

After editing the config, restart the user service:

```bash
systemctl --user restart sub-spliter.service
```

## Everyday Commands

| Action | Command |
| :--- | :--- |
| Check crossover status | `systemctl --user status sub-spliter.service` |
| Follow crossover logs | `journalctl --user -u sub-spliter.service -f` |
| Restart crossover | `systemctl --user restart sub-spliter.service` |
| Check USB relay status | `sub-relay status` |
| Manually toggle relay | `sub-relay on` / `sub-relay off` |
| List available audio sinks | `pactl list sinks short` |
| Uninstall (keep config) | `./uninstall.sh` |
| Uninstall (remove config) | `./uninstall.sh --purge` |

## Repository Structure

```text
linux-sub-spliter/
├── install.sh                    # All-in-one distro-aware installer
├── uninstall.sh                  # Clean uninstaller
├── config/
│   └── sub-spliter.conf.example  # Default configuration template
├── src/
│   ├── sub_relay.sh              # Safe CH340/LCUS-1 USB relay controller
│   └── sub_spliter.py            # PipeWire/PulseAudio LADSPA crossover daemon
└── systemd/
    ├── 99-usb-sub-relay.rules    # Persistent /dev/usb-sub-relay udev rule
    ├── sub-relay.service         # System service (boot/shutdown relay safety)
    ├── sub-spliter.service       # User service (PipeWire crossover lifecycle)
    └── sub-spliter-sleep.sh      # Systemd sleep/resume coordination hook
```

## Credits

Originally inspired by [pyxover-linux](https://github.com/RzEazy/pyxover-linux), rewritten for parallel PipeWire/LADSPA routing, zero Python dependencies, and coordinated USB relay power management.

## License

MIT
