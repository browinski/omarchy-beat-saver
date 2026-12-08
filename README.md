# Omarchy Beat Saver

A screensaver replacement for Omarchy 4.6. It keeps Omarchy's idle, lock, wake, and screensaver-timeout behavior, while drawing a fullscreen animated pulse that follows audio from PipeWire. It uses a steady 128 BPM when it cannot identify a stable rhythm.

## What it does

- Replaces the built-in `omarchy.idle` service through Omarchy's plugin-clone mechanism.
- Captures either the default system-output monitor or the default microphone only while the screensaver is visible.
- Processes audio in memory. It never writes microphone or system audio to disk.
- Falls back to 128 BPM when the source is missing, silent, or rhythm detection is unstable.
- Keeps the existing Omarchy idle timeout, stay-awake toggle, screensaver inhibition, lock timeout, and wake behavior.

## Install

```bash
omarchy plugin add https://github.com/browinski/omarchy-beat-saver.git --enable
omarchy-restart-shell
```

Restarting the long-running Omarchy shell makes the newly enabled idle-service clone take effect. Enabling the plugin makes it the active clone of Omarchy's idle service and disables the stock idle service. `omarchy plugin disable io.github.browinski.omarchy-beat-saver` restores the stock service.

## Preview

```bash
omarchy-shell beat-saver preview
```

Click the preview to close it, or run `omarchy-shell beat-saver close`.

## Audio source

By default, the plugin listens to the system output monitor. Choose another input by creating `~/.config/omarchy/beat-saver.json`:

```json
{
  "input": "system",
  "fallbackBpm": 128
}
```

Run `bash ~/.config/omarchy/plugins/io.github.browinski.omarchy-beat-saver/configure.sh microphone` to follow the default microphone, or add `auto` to prefer system output and then try the microphone. Add a BPM argument to change the fallback, for example `bash ~/.config/omarchy/plugins/io.github.browinski.omarchy-beat-saver/configure.sh system 128`. `fallbackBpm` accepts values from 40 to 220.

Preview and idle activation require an explicitly unlocked session before starting audio capture. The plugin keeps checking the lock while active and stops capture and closes the overlay if the session locks or lock status cannot be verified. Unlocking does not restart the previous preview or capture. If PipeWire capture is unavailable, the visualizer continues at the configured fallback tempo.

## Requirements

- Omarchy 4.6 or later
- PipeWire with `pw-record` and `pw-dump` (standard Omarchy audio stack)
- Python 3 (standard library only)

## Remove

```bash
omarchy plugin remove io.github.browinski.omarchy-beat-saver
```

## License and upstream code

MIT. `Service.qml` and `IdleModel.js` are adapted from Omarchy's idle service (Tobias Lütke); the audio detector and visualizer are original plugin code. See `LICENSE` for copyright and license terms.
