"""Run with python3 -m unittest discover -s tests."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

DETECTOR = Path(__file__).resolve().parents[1] / "BeatDetector.py"


class LockPolicyTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.state = root / "lock"
        self.pidfile = root / "record.pid"
        self.config = root / "omarchy"
        self.config.mkdir()
        (self.config / "beat-saver.json").write_text(json.dumps({"input": "microphone"}))
        self.env = {
            **os.environ,
            "PATH": f"{root}:{os.environ['PATH']}",
            "XDG_CONFIG_HOME": str(root),
            "LOCK_STATE": str(self.state),
            "RECORDER_PID": str(self.pidfile),
        }
        for name, script in {
            "omarchy-shell": 'case "$(cat "$LOCK_STATE")" in error) exit 1 ;; *) cat "$LOCK_STATE" ;; esac',
            "pactl": "echo test-microphone",
            "pw-record": 'echo $$ > "$RECORDER_PID"; exec sleep 30',
        }.items():
            f = root / name
            f.write_text("#!/bin/sh\n" + script + "\n")
            f.chmod(0o755)

    def launch(self):
        process = subprocess.Popen(
            [sys.executable, str(DETECTOR)], env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        self.addCleanup(self.cleanup_process, process)
        return process

    @staticmethod
    def cleanup_process(process):
        if process.poll() is None:
            process.terminate()
        try:
            process.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()

    def wait_for_recorder(self):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if self.pidfile.exists() and self.pidfile.read_text().strip():
                return int(self.pidfile.read_text())
            time.sleep(0.01)
        self.fail("recorder never started")

    def test_locked_or_unknown_never_starts_recorder(self):
        for state in ("true", "error", "unexpected"):
            with self.subTest(state=state):
                self.state.write_text(state)
                process = self.launch()
                output, err = process.communicate(timeout=3)
                self.assertEqual(process.returncode, 0, err)
                self.assertEqual(output, b"")
                self.assertFalse(self.pidfile.exists())

    def assert_active_capture_stops(self, new_state):
        self.state.write_text("false")
        process = self.launch()
        pid = self.wait_for_recorder()
        if new_state is None:
            process.terminate()
        else:
            self.state.write_text(new_state)
        _, err = process.communicate(timeout=3)
        self.assertEqual(process.returncode, 0, err)
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)

    def test_external_lock_reaps_recorder_even_if_it_produces_no_audio(self):
        self.assert_active_capture_stops("true")

    def test_loss_of_lock_status_reaps_recorder(self):
        self.assert_active_capture_stops("error")

    def test_close_during_recorder_startup_reaps_recorder(self):
        self.assert_active_capture_stops(None)


if __name__ == "__main__":
    unittest.main()
