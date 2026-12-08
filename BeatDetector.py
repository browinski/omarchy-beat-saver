#!/usr/bin/env python3
"""Stream beat and level data from PipeWire without recording audio to disk."""

from __future__ import annotations

import array
import json
import math
import os
import select
import shutil
import signal
import subprocess
import sys
import time
from collections import deque
from pathlib import Path

RATE = 22050
CHUNK_SECONDS = 0.10
CHUNK_SAMPLES = int(RATE * CHUNK_SECONDS)
FALLBACK_BPM = 128.0
LOCK_CHECK_INTERVAL = 0.15
LOCK_CHECK_TIMEOUT = 0.35
stopping = False


def run_capture(args: list[str], timeout: float = 1.0) -> str:
    try:
        return subprocess.run(args, check=True, capture_output=True, text=True, timeout=timeout).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def session_unlocked() -> bool:
    # Only an explicit, successful "false" permits capture. IPC errors fail closed.
    if stopping:
        return False
    state = run_capture(["omarchy-shell", "lock", "isLocked"], timeout=LOCK_CHECK_TIMEOUT)
    return state == "false" and not stopping


def default_target(kind: str) -> str:
    """Find the default PipeWire-Pulse source name for monitor or microphone."""
    if shutil.which("pactl"):
        if kind == "system":
            sink = run_capture(["pactl", "get-default-sink"])
            if sink:
                return sink + ".monitor"
        else:
            source = run_capture(["pactl", "get-default-source"])
            if source and not source.endswith(".monitor"):
                return source

    dump = run_capture(["pw-dump"], timeout=2.0)
    if dump:
        try:
            nodes = json.loads(dump)
            sources = []
            for item in nodes:
                props = item.get("info", {}).get("props", {})
                if props.get("media.class") != "Audio/Source":
                    continue
                name = str(props.get("node.name", ""))
                if name:
                    sources.append(name)
            monitors = [name for name in sources if name.endswith(".monitor")]
            microphones = [name for name in sources if not name.endswith(".monitor")]
            choices = monitors if kind == "system" else microphones
            if choices:
                return choices[0]
        except (ValueError, TypeError, AttributeError):
            pass
    return ""


def load_config() -> tuple[str, float]:
    config_path = Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))) / "omarchy" / "beat-saver.json"
    source, fallback = "system", FALLBACK_BPM
    try:
        config = json.loads(config_path.read_text(encoding="utf-8"))
        if config.get("input") in ("system", "microphone", "auto"):
            source = config["input"]
        value = float(config.get("fallbackBpm", fallback))
        if math.isfinite(value) and 40.0 <= value <= 220.0:
            fallback = value
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        pass
    return source, fallback


def start_audio(source: str) -> tuple[subprocess.Popen[bytes] | None, str]:
    if not shutil.which("pw-record"):
        return None, "no-audio-device"

    modes = [source]
    if source == "auto":
        modes = ["system", "microphone"]
    for mode in modes:
        target = default_target(mode)
        if not target:
            continue
        if not session_unlocked():
            return None, "no-audio-device"
        command = [
            "pw-record", "--target", target, "--format", "s16", "--rate", str(RATE),
            "--channels", "1", "--latency", "50ms", "-",
        ]
        try:
            process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
            time.sleep(0.10)
            if stopping or process.poll() is None:
                return process, mode
            process.wait()
            if process.stdout:
                process.stdout.close()
        except (OSError, subprocess.SubprocessError):
            continue
    return None, "no-audio-device"


def emit(payload: dict[str, object]) -> None:
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def _stop_cleanly(_signum: int, _frame: object) -> None:
    # Do not interrupt Popen between spawning the recorder and saving its handle.
    global stopping
    stopping = True


def main() -> None:
    signal.signal(signal.SIGTERM, _stop_cleanly)
    signal.signal(signal.SIGINT, _stop_cleanly)
    if not session_unlocked():
        return
    requested_source, fallback_bpm = load_config()
    audio_process = None
    actual_source = "no-audio-device"
    next_lock_check = 0.0
    levels: deque[float] = deque(maxlen=32)
    onsets: deque[float] = deque(maxlen=9)
    interval_history: deque[float] = deque(maxlen=7)
    bpm = fallback_bpm
    last_valid_rhythm = 0.0
    last_onset = 0.0
    last_fallback_beat = time.monotonic()
    smoothed_level = 0.0

    try:
        audio_process, actual_source = start_audio(requested_source)
        while not stopping:
            now = time.monotonic()
            if now >= next_lock_check:
                if not session_unlocked():
                    break
                next_lock_check = now + LOCK_CHECK_INTERVAL
            rms = 0.0
            if audio_process and audio_process.stdout and audio_process.poll() is None:
                try:
                    ready, _, _ = select.select([audio_process.stdout], [], [], CHUNK_SECONDS)
                    raw = os.read(audio_process.stdout.fileno(), CHUNK_SAMPLES * 2) if ready and not stopping else b""
                    if len(raw) >= 2:
                        if len(raw) % 2:
                            raw = raw[:-1]
                        samples = array.array("h")
                        samples.frombytes(raw)
                        if sys.byteorder != "little":
                            samples.byteswap()
                        rms = math.sqrt(sum(sample * sample for sample in samples) / max(1, len(samples))) / 32768.0
                except (OSError, ValueError):
                    rms = 0.0
            else:
                time.sleep(CHUNK_SECONDS)

            baseline = sum(levels) / len(levels) if levels else 0.0
            previous = levels[-1] if levels else 0.0
            onset = rms > max(0.008, baseline * 1.45) and rms > max(0.008, previous * 1.2) and now - last_onset > 0.25
            if onset:
                if onsets:
                    interval = now - onsets[-1]
                    if 0.32 <= interval <= 1.50:
                        interval_history.append(interval)
                    else:
                        interval_history.clear()
                onsets.append(now)
                last_onset = now

                if len(interval_history) >= 3:
                    mean = sum(interval_history) / len(interval_history)
                    variation = math.sqrt(sum((value - mean) ** 2 for value in interval_history) / len(interval_history)) / mean
                    if variation <= 0.22:
                        detected = 60.0 / mean
                        while detected < 60.0:
                            detected *= 2.0
                        while detected > 180.0:
                            detected /= 2.0
                        bpm = detected
                        last_valid_rhythm = now

            levels.append(rms)
            smoothed_level = max(min(rms * 7.5, 1.0), smoothed_level * 0.78)
            rhythmic = last_valid_rhythm > 0 and now - last_valid_rhythm < 3.2
            if rhythmic:
                beat = onset
                mode = "detected"
            else:
                bpm = fallback_bpm
                beat_interval = 60.0 / bpm
                beat = now >= last_fallback_beat + beat_interval
                if beat:
                    last_fallback_beat = now
                mode = "fallback"

            if stopping:
                break
            emit({
                "bpm": round(bpm, 1),
                "level": round(smoothed_level, 3),
                "beat": bool(beat),
                "source": actual_source,
                "mode": mode,
            })
    finally:
        if audio_process:
            if audio_process.poll() is None:
                audio_process.terminate()
                try:
                    audio_process.wait(timeout=0.15)
                except subprocess.TimeoutExpired:
                    audio_process.kill()
                    audio_process.wait()
            if audio_process.stdout:
                audio_process.stdout.close()


if __name__ == "__main__":
    main()
