#!/usr/bin/env python3
"""Exercise the installed Linux launcher's terminal/process contract offline."""
import errno
import json
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import subprocess
import tempfile
import time
import unittest


PROBE = r'''#!/usr/bin/env python3
import json, os, sys, time
mask = os.umask(0)
os.umask(mask)
report = {
    "pid": os.getpid(), "sid": os.getsid(0), "pgrp": os.getpgrp(),
    "cwd": os.getcwd(), "argv": sys.argv[1:], "umask": mask,
    "fds": [os.readlink("/proc/self/fd/" + str(i)) for i in range(3)],
}
if os.environ.get("NITRO_LAUNCHER_PROBE_MODE") == "cli":
    report["stdin"] = sys.stdin.read()
    print(json.dumps(report), flush=True)
    print("probe stderr", file=sys.stderr, flush=True)
    sys.exit(23)
with open(os.environ["NITRO_LAUNCHER_PROBE_REPORT"], "w") as out:
    json.dump(report, out)
print("probe stdout", flush=True)
print("probe stderr", file=sys.stderr, flush=True)
while True:
    time.sleep(1)
'''


def alive(pid):
    try:
        return Path(f"/proc/{pid}/stat").read_text().split(")", 1)[1].split()[0] != "Z"
    except FileNotFoundError:
        return False


class LauncherTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="nitro launcher ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.prefix = self.root / "install with spaces"
        self.launcher = self.prefix / "bin/nitro"
        self.editor = self.prefix / "lib/nitro/nitro"
        self.launcher.parent.mkdir(parents=True)
        self.editor.parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).with_name("nitro-launcher.sh"), self.launcher)
        self.launcher.chmod(0o755)
        self.editor.write_text(PROBE)
        self.editor.chmod(0o755)
        self.cwd = self.root / "project with spaces"
        self.cwd.mkdir()
        self.report_path = self.root / "report.json"
        self.state = self.root / "state with spaces"
        self.env = os.environ | {
            "XDG_STATE_HOME": str(self.state),
            "NITRO_LAUNCHER_PROBE_REPORT": str(self.report_path),
        }
        mask = os.umask(0)
        os.umask(mask)
        self.umask = mask

    def report(self):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                report = json.loads(self.report_path.read_text())
                self.addCleanup(self.stop, report["pid"])
                return report
            except (FileNotFoundError, json.JSONDecodeError):
                time.sleep(0.01)
        self.fail("detached editor did not start")

    @staticmethod
    def stop(pid):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            return
        deadline = time.monotonic() + 2
        while alive(pid) and time.monotonic() < deadline:
            time.sleep(0.01)
        if alive(pid):
            os.kill(pid, signal.SIGKILL)

    def launch(self, args):
        result = subprocess.run(
            [str(self.launcher), *args], cwd=self.cwd, env=self.env,
            input="", capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "")
        return self.report()

    def test_paths_arguments_logging_and_umask_survive_detachment(self):
        args = ["folder with spaces", "--file", "literal;$(not a command).zig"]
        report = self.launch(args)
        self.assertTrue(alive(report["pid"]))
        self.assertEqual(report["argv"], args)
        self.assertEqual(report["cwd"], str(self.cwd))
        self.assertEqual(report["sid"], report["pid"])
        self.assertEqual(report["pgrp"], report["pid"])
        self.assertNotEqual(report["sid"], os.getsid(0))
        self.assertEqual(report["umask"], self.umask)
        log = self.state / "nitro/launcher.log"
        self.assertEqual(report["fds"], ["/dev/null", str(log), str(log)])
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)
        deadline = time.monotonic() + 5
        while "probe stderr" not in log.read_text() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertIn("probe stdout", log.read_text())
        self.assertIn("probe stderr", log.read_text())

    def test_end_of_options_filename_is_preserved(self):
        self.assertEqual(self.launch(["--", "-filename"])["argv"], ["--", "-filename"])

    def test_cli_and_foreground_keep_stdio_and_exit_status(self):
        cases = [
            (["version"], ["version"]),
            (["--version"], ["--version"]),
            (["run", "--frames", "2"], ["run", "--frames", "2"]),
            (["notebook", "convert", "a.py", "b.ipynb"], ["notebook", "convert", "a.py", "b.ipynb"]),
            (["--foreground"], []),
            (["--foreground", "."], ["."]),
        ]
        for args, expected in cases:
            with self.subTest(args=args):
                result = subprocess.run(
                    [str(self.launcher), *args], cwd=self.cwd,
                    env=self.env | {"NITRO_LAUNCHER_PROBE_MODE": "cli"},
                    input="terminal input", capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(result.returncode, 23)
                self.assertEqual(result.stderr, "probe stderr\n")
                report = json.loads(result.stdout)
                self.assertEqual(report["argv"], expected)
                self.assertEqual(report["stdin"], "terminal input")
                self.assertEqual(report["sid"], os.getsid(0))
        self.assertFalse(self.state.exists())

    def test_missing_editor_fails_in_the_calling_terminal(self):
        self.editor.unlink()
        result = subprocess.run([str(self.launcher)], env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Nitro editor is missing", result.stderr)
        self.assertFalse(self.state.exists())

    def test_bare_and_dot_launch_survive_closing_the_terminal(self):
        for args in ([], ["."]):
            with self.subTest(args=args):
                self.report_path.unlink(missing_ok=True)
                shell_pid, master = pty.fork()
                if shell_pid == 0:
                    os.chdir(self.cwd)
                    os.execve("/bin/bash", [
                        "bash", "--noprofile", "--norc", "-c",
                        '"$@"; printf "LAUNCH_RETURNED\\n"; exec sleep 30',
                        "launcher-test", str(self.launcher), *args,
                    ], self.env)
                try:
                    output = b""
                    deadline = time.monotonic() + 5
                    while b"LAUNCH_RETURNED" not in output and time.monotonic() < deadline:
                        if select.select([master], [], [], 0.1)[0]:
                            try:
                                output += os.read(master, 4096)
                            except OSError as error:
                                if error.errno != errno.EIO:
                                    raise
                                break
                    self.assertIn(b"LAUNCH_RETURNED", output)
                    report = self.report()
                    self.assertNotEqual(report["sid"], shell_pid)
                    self.assertEqual(report["argv"], args)
                    self.assertEqual(report["cwd"], str(self.cwd))
                    os.close(master)
                    master = None
                    # Closing the PTY must actually terminate its session leader.
                    deadline = time.monotonic() + 3
                    while time.monotonic() < deadline:
                        waited, status = os.waitpid(shell_pid, os.WNOHANG)
                        if waited:
                            shell_pid = None
                            self.assertTrue(os.WIFSIGNALED(status))
                            self.assertEqual(os.WTERMSIG(status), signal.SIGHUP)
                            break
                        time.sleep(0.01)
                    self.assertIsNone(shell_pid, "terminal session survived PTY closure")
                    time.sleep(0.1)
                    self.assertTrue(alive(report["pid"]), "editor died with the terminal")
                finally:
                    if master is not None:
                        os.close(master)
                    if shell_pid is not None:
                        self.stop(shell_pid)
                        os.waitpid(shell_pid, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
