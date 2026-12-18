#!/usr/bin/env python3
"""
linux-sub-spliter: Native PipeWire/PulseAudio LADSPA 2-way subwoofer crossover
with coordinated USB relay power control and anti-pop sequencing.

Zero external Python dependencies (uses Python 3 stdlib + pactl + swh-plugins).
"""

import logging
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List, Optional, Tuple

logging.basicConfig(
    level=logging.INFO,
    format="[sub-spliter] %(levelname)s: %(message)s",
)
log = logging.getLogger("sub-spliter")

DEFAULT_CONFIG: Dict[str, str] = {
    "MAIN_SINK": "Focusrite",
    "SUB_SINK": "pci-.*(pro-output|analog-stereo)",
    "CROSSOVER_HZ": "80",
    "RESONANCE": "0.65",
    "HIGHPASS_MAIN": "true",
    "SUB_MONO": "true",
    "SUB_LATENCY_MS": "10",
    "MAIN_LATENCY_MS": "10",
    "SUB_VOLUME": "100%",
    "MAIN_VOLUME": "-7.7dB 0dB",
    "VIRTUAL_SINK_NAME": "xover_master",
    "VIRTUAL_SINK_DESC": "Subwoofer_Main_Crossover",
    "ENABLE_RELAY": "true",
    "RELAY_PORT": "auto",
    "RELAY_ON_DELAY": "0.8",
    "RELAY_OFF_DELAY": "0.3",
    "DEVICE_WAIT_TIMEOUT": "20",
    "RELAY_WAIT_TIMEOUT": "8",
}


def parse_bool(val: str) -> bool:
    return val.strip().lower() in ("1", "true", "yes", "on")


def load_config() -> Dict[str, str]:
    cfg = dict(DEFAULT_CONFIG)
    xdg = os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))
    paths = [
        Path("/etc/sub-spliter/config.conf"),
        Path(xdg) / "sub-spliter" / "config.conf",
    ]
    for path in paths:
        if not path.is_file():
            continue
        log.info("Loading config from %s", path)
        for raw_line in path.read_text(encoding="utf-8").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip().strip('"').strip("'")
            cfg[key] = val
    return cfg


def run_cmd(cmd: List[str], check: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, check=check)


def list_sinks() -> List[str]:
    r = run_cmd(["pactl", "list", "sinks", "short"])
    if r.returncode != 0:
        return []
    sinks = []
    for line in r.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            sinks.append(parts[1])
    return sinks


def resolve_sink(pattern: str, sinks: List[str], exclude: Optional[set] = None) -> Optional[str]:
    exclude = exclude or set()
    # 1. Exact match
    if pattern in sinks and pattern not in exclude:
        return pattern
    # 2. Regex / case-insensitive substring match
    try:
        regex = re.compile(pattern, re.IGNORECASE)
    except re.error:
        regex = None

    for sink in sinks:
        if sink in exclude:
            continue
        if regex and regex.search(sink):
            return sink
        if pattern.lower() in sink.lower():
            return sink
    return None


def wait_for_sinks(
    main_pattern: str,
    sub_pattern: str,
    virtual_names: set,
    timeout: float,
) -> Tuple[str, str]:
    deadline = time.monotonic() + timeout
    while True:
        sinks = list_sinks()
        main_sink = resolve_sink(main_pattern, sinks, exclude=virtual_names)
        sub_sink = resolve_sink(sub_pattern, sinks, exclude=virtual_names | ({main_sink} if main_sink else set()))
        if main_sink and sub_sink:
            return main_sink, sub_sink

        if time.monotonic() >= deadline:
            raise RuntimeError(
                f"Timed out waiting for sinks after {timeout}s. "
                f"Matched MAIN={main_sink!r}, SUB={sub_sink!r}. Available: {sinks}"
            )
        time.sleep(0.5)


def set_sink_mute(sink: str, muted: bool) -> None:
    run_cmd(["pactl", "set-sink-mute", sink, "1" if muted else "0"])


def parse_pa_volume_token(token: str) -> str:
    """Convert absolute dB tokens (e.g. '-6dB', '0dB') to exact PulseAudio/PipeWire integer volume."""
    m = re.fullmatch(r"([+-]?\d+(?:\.\d+)?)db", token.strip(), re.IGNORECASE)
    if m:
        db = float(m.group(1))
        pa_vol = max(0, min(65536 * 2, round(65536 * (10.0 ** (db / 60.0)))))
        return str(pa_vol)
    return token


def set_sink_volume(sink: str, volume: str) -> None:
    tokens = [parse_pa_volume_token(t) for t in volume.split()]
    if not tokens:
        return
    r = run_cmd(["pactl", "set-sink-volume", sink] + tokens)
    if r.returncode != 0 and r.stderr.strip():
        log.warning("set-sink-volume %s %s failed: %s", sink, tokens, r.stderr.strip())


def move_all_sink_inputs(target_sink: str, ignore_sinks: Optional[set] = None) -> None:
    ignore_sinks = ignore_sinks or set()
    r = run_cmd(["pactl", "list", "short", "sink-inputs"])
    if r.returncode != 0:
        return

    # Map sink index -> sink name so we don't move our own loopback streams
    sinks_raw = run_cmd(["pactl", "list", "sinks", "short"])
    idx_to_name: Dict[str, str] = {}
    if sinks_raw.returncode == 0:
        for line in sinks_raw.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 2:
                idx_to_name[parts[0]] = parts[1]

    for line in r.stdout.splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        stream_id, sink_idx = parts[0], parts[1]
        sink_name = idx_to_name.get(sink_idx, "")
        if sink_name in ignore_sinks or sink_name == target_sink:
            continue
        run_cmd(["pactl", "move-sink-input", stream_id, target_sink])


def cleanup_stale_modules(names: set) -> None:
    r = run_cmd(["pactl", "list", "modules", "short"])
    if r.returncode != 0:
        return
    to_unload: List[str] = []
    for line in r.stdout.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3:
            continue
        mod_id, _mod_name, mod_args = parts
        if any(f"sink_name={n}" in mod_args or f"source={n}.monitor" in mod_args for n in names):
            to_unload.append(mod_id)
    for mod_id in reversed(to_unload):
        log.info("Cleaning up stale module %s", mod_id)
        run_cmd(["pactl", "unload-module", mod_id])


class SubSpliterDaemon:
    def __init__(self, cfg: Dict[str, str]) -> None:
        self.cfg = cfg
        self.running = True
        self.cleaned_up = False
        self.loaded_modules: List[str] = []
        self.main_sink: Optional[str] = None
        self.sub_sink: Optional[str] = None

        self.virtual_sink = cfg["VIRTUAL_SINK_NAME"]
        self.sub_lp_sink = "sub_lowpass"
        self.main_hp_sink = "main_highpass"
        self.virtual_names = {self.virtual_sink, self.sub_lp_sink, self.main_hp_sink}

        self.enable_relay = parse_bool(cfg["ENABLE_RELAY"])
        self.highpass_main = parse_bool(cfg["HIGHPASS_MAIN"])
        self.sub_mono = parse_bool(cfg["SUB_MONO"])
        self.relay_bin = shutil.which("sub-relay") or str(Path(__file__).with_name("sub_relay.sh"))

    def relay(self, action: str) -> None:
        if not self.enable_relay:
            return
        if not os.path.exists(self.relay_bin):
            log.warning("Relay binary not found at %s; skipping.", self.relay_bin)
            return
        r = run_cmd([self.relay_bin, action])
        if r.stdout.strip():
            log.info("%s", r.stdout.strip())
        if r.stderr.strip():
            log.warning("%s", r.stderr.strip())

    def load_module(self, args: List[str]) -> str:
        r = run_cmd(["pactl", "load-module"] + args)
        if r.returncode != 0 or not r.stdout.strip():
            raise RuntimeError(f"Failed to load {args[0]}: {r.stderr.strip()}")
        mod_id = r.stdout.strip()
        self.loaded_modules.append(mod_id)
        log.info("Loaded module %s: %s", mod_id, args[0])
        return mod_id

    def start(self) -> None:
        timeout = float(self.cfg["DEVICE_WAIT_TIMEOUT"])
        log.info("Waiting for audio sinks (timeout=%ss)...", int(timeout))
        self.main_sink, self.sub_sink = wait_for_sinks(
            self.cfg["MAIN_SINK"],
            self.cfg["SUB_SINK"],
            self.virtual_names,
            timeout,
        )
        log.info("Resolved MAIN_SINK : %s", self.main_sink)
        log.info("Resolved SUB_SINK  : %s", self.sub_sink)

        # Remove any leftover modules from a previous crash
        cleanup_stale_modules(self.virtual_names)

        # Anti-pop step 1: mute sub sink before energizing relay
        set_sink_mute(self.sub_sink, True)

        # Anti-pop step 2: power ON subwoofer relay and let amp stabilize
        if self.enable_relay:
            self.relay("on")
            if not self.running:
                return
            on_delay = float(self.cfg["RELAY_ON_DELAY"])
            if on_delay > 0:
                time.sleep(on_delay)
        if not self.running:
            return

        crossover_hz = self.cfg["CROSSOVER_HZ"]
        resonance = self.cfg["RESONANCE"]
        sub_latency = self.cfg["SUB_LATENCY_MS"]
        main_latency = self.cfg["MAIN_LATENCY_MS"]

        # 1. Master virtual null sink (unified volume control + parallel split point)
        null_mod = self.load_module([
            "module-null-sink",
            f"sink_name={self.virtual_sink}",
            f"sink_properties=device.description={self.cfg['VIRTUAL_SINK_DESC']}",
        ])
        self.null_module_id = null_mod

        # 2. Set virtual master sink as default and migrate existing app streams
        #    BEFORE loading LADSPA/loopback modules so we never touch internal streams.
        run_cmd(["pactl", "set-default-sink", self.virtual_sink])
        move_all_sink_inputs(self.virtual_sink)

        # 3. Low-pass LADSPA sink for subwoofer (explicit FL,FR so mono upmixes to both L & R pins)
        self.load_module([
            "module-ladspa-sink",
            f"sink_name={self.sub_lp_sink}",
            f"master={self.sub_sink}",
            "channels=2",
            "channel_map=front-left,front-right",
            "plugin=butterworth_1902",
            "label=buttlow_iir",
            f"control={crossover_hz},{resonance}",
        ])

        # 4. Optional high-pass LADSPA sink for Focusrite / main speakers
        if self.highpass_main:
            self.load_module([
                "module-ladspa-sink",
                f"sink_name={self.main_hp_sink}",
                f"master={self.main_sink}",
                "plugin=butterworth_1902",
                "label=butthigh_iir",
                f"control={crossover_hz},{resonance}",
            ])
            main_target = self.main_hp_sink
        else:
            main_target = self.main_sink

        # 5. Parallel loopbacks from master virtual sink monitor to sub and main
        sub_loopback_args = [
            "module-loopback",
            f"source={self.virtual_sink}.monitor",
            f"sink={self.sub_lp_sink}",
            f"latency_msec={sub_latency}",
            "sink_dont_move=true",
            "source_dont_move=true",
        ]
        if self.sub_mono:
            # Downmix L+R to mono -> upmixed identically to both L & R on sub_lowpass
            sub_loopback_args.extend(["channels=1", "channel_map=mono"])
        self.load_module(sub_loopback_args)

        self.load_module([
            "module-loopback",
            f"source={self.virtual_sink}.monitor",
            f"sink={main_target}",
            f"latency_msec={main_latency}",
            "sink_dont_move=true",
            "source_dont_move=true",
        ])

        # 6. Apply optional branch trim volumes (supports per-channel e.g. "-6dB 0dB")
        set_sink_volume(self.sub_lp_sink, self.cfg.get("SUB_VOLUME", ""))
        set_sink_volume(main_target, self.cfg.get("MAIN_VOLUME", ""))

        # Anti-pop step 3: unmute sub sink now that routing is settled
        set_sink_mute(self.sub_sink, False)

        mode_str = f"High-Pass @ {crossover_hz}Hz" if self.highpass_main else "Full-Range"
        sub_ch_str = "Mono (L+R)" if self.sub_mono else "Stereo"
        log.info(
            "Crossover active | Sub: %s Low-Pass @ %sHz (%sms) | Main: %s (%sms)",
            sub_ch_str,
            crossover_hz,
            sub_latency,
            mode_str,
            main_latency,
        )

    def stop(self) -> None:
        if self.cleaned_up:
            return
        self.cleaned_up = True
        self.running = False
        log.info("Shutting down crossover cleanly...")

        # Anti-pop step 1: mute sub immediately
        if self.sub_sink:
            set_sink_mute(self.sub_sink, True)

        # Unload loopbacks and LADSPA sinks first (keep null sink briefly)
        null_id = getattr(self, "null_module_id", None)
        for mod_id in reversed(self.loaded_modules):
            if mod_id == null_id:
                continue
            run_cmd(["pactl", "unload-module", mod_id])
            log.info("Unloaded module %s", mod_id)

        # Restore default sink and move app streams back to Focusrite/main
        if self.main_sink:
            run_cmd(["pactl", "set-default-sink", self.main_sink])
            move_all_sink_inputs(self.main_sink)

        # Finally unload the virtual null sink
        if null_id and null_id in self.loaded_modules:
            run_cmd(["pactl", "unload-module", null_id])
            log.info("Unloaded module %s", null_id)
        self.loaded_modules.clear()

        # Anti-pop step 2: short pause, then cut relay power
        if self.enable_relay:
            off_delay = float(self.cfg["RELAY_OFF_DELAY"])
            if off_delay > 0:
                time.sleep(off_delay)
            self.relay("off")

        # Restore unmuted state on sub sink after relay power is off
        if self.sub_sink:
            set_sink_mute(self.sub_sink, False)

        log.info("Stopped.")

    def monitor_loop(self) -> int:
        """Lightweight health monitor (checks every 5s; zero CPU overhead)."""
        while self.running:
            time.sleep(5)
            if not self.running:
                break
            sinks = list_sinks()
            if not sinks:
                log.warning("PipeWire/PulseAudio unavailable; exiting for systemd restart.")
                return 1
            if self.main_sink not in sinks or self.sub_sink not in sinks:
                log.warning("Target audio sink disappeared (hotplug/suspend); exiting for restart.")
                return 1
            if self.virtual_sink not in sinks:
                log.warning("Virtual sink %s vanished; exiting for restart.", self.virtual_sink)
                return 1
        return 0


def main() -> int:
    cfg = load_config()
    daemon = SubSpliterDaemon(cfg)

    def handle_signal(signum: int, _frame: object) -> None:
        log.info("Received signal %d", signum)
        daemon.running = False

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    exit_code = 0
    try:
        daemon.start()
        exit_code = daemon.monitor_loop()
    except Exception as exc:
        log.error("Fatal error: %s", exc)
        exit_code = 1
    finally:
        daemon.stop()

    return exit_code


if __name__ == "__main__":
    sys.exit(main())
