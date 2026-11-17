#!/usr/bin/env python3
"""Offline process-lifetime checks; no desktop or user process is touched."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest


ROUTER = Path(__file__).with_name("with-routing.sh")


class RoutingTests(unittest.TestCase):
    def test_interrupted_smoke_reaps_only_its_child(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = root / "child.pid"
            hyprctl = root / "hyprctl"
            hyprctl.write_text("#!/bin/sh\nprintf '[]\\n'\n")
            hyprctl.chmod(0o755)
            child = root / "child.py"
            child.write_text(
                "import os, pathlib, signal, sys, time\n"
                "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
                "pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n"
                "while True: time.sleep(1)\n"
            )
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}")
            unrelated = subprocess.Popen(["sleep", "30"])
            wrapper = subprocess.Popen(
                ["bash", str(ROUTER), "--", "python3", str(child), str(marker)],
                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            child_pid = None
            try:
                deadline = time.monotonic() + 5
                while not marker.exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertTrue(marker.exists(), "smoke child never started")
                child_pid = int(marker.read_text())
                wrapper.terminate()
                self.assertEqual(wrapper.wait(timeout=5), 143)
                with self.assertRaises(ProcessLookupError):
                    os.kill(child_pid, 0)
                self.assertIsNone(unrelated.poll(), "cleanup killed an unrelated process")
            finally:
                if wrapper.poll() is None:
                    wrapper.kill()
                    wrapper.wait()
                if child_pid is not None:
                    try:
                        os.kill(child_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                unrelated.terminate()
                unrelated.wait()

    def test_child_failure_reaches_caller(self):
        with tempfile.TemporaryDirectory() as directory:
            hyprctl = Path(directory) / "hyprctl"
            hyprctl.write_text("#!/bin/sh\nprintf '[]\\n'\n")
            hyprctl.chmod(0o755)
            result = subprocess.run(
                ["bash", str(ROUTER), "--", "bash", "-c", "exit 23"],
                env=dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}"),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
            )
            self.assertEqual(result.returncode, 23)


if __name__ == "__main__":
    unittest.main(verbosity=2)
