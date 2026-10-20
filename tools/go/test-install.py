#!/usr/bin/env python3
"""Offline installer checks. No real downloads, Go builds, or user writes."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

INSTALLER = Path(__file__).resolve().parents[2] / "src/editor/go_tools_install.sh"


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="nitro go tools ")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.fake = self.root / "commands"
        self.fake.mkdir()
        for command in ["mkdir", "flock", "mktemp", "rm", "ln", "mv", "timeout", "chmod", "uname", "sha256sum", "tar"]:
            (self.fake / command).symlink_to(f"/usr/bin/{command}")
        self.home = self.root / "home"
        self.home.mkdir()
        self.data = self.root / "data"
        self.bin = self.data / "nitro/go/bin"
        self.env = dict(os.environ, HOME=str(self.home), XDG_DATA_HOME=str(self.data),
                        XDG_BIN_HOME=str(self.home / "bin"), PATH=str(self.fake),
                        NITRO_TEST_CALLS=str(self.root / "calls"))
        self.write_command("go", '''#!/bin/bash
set -eu
if [[ $1 == env ]]; then printf '/usr/lib/go\\n'; exit; fi
[[ $1 == install ]]
package=${2%@*}; name=${package##*/}
printf '%s|%s|%s|%s\\n' "$name" "${GOFLAGS:-}" "${GOWORK:-}" "${GOOS:-}" >> "$NITRO_TEST_CALLS"
[[ $name != ${NITRO_TEST_FAIL:-} ]] || exit 1
printf '#!/bin/sh\\nexit 0\\n' > "$GOBIN/$name"
chmod +x "$GOBIN/$name"
''')
        self.write_command("gofmt", "#!/bin/sh\nexit 0\n")

    def write_command(self, name, source):
        path = self.fake / name
        path.write_text(source)
        path.chmod(0o755)
        return path

    def run_installer(self, *args, ok=True):
        result = subprocess.run(["/bin/bash", str(INSTALLER), *args], env=self.env,
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result

    def calls(self):
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def test_check_is_read_only_and_lsp_stage_skips_optional_tools(self):
        self.run_installer("--check", ok=False)
        self.assertFalse(self.data.exists())
        self.assertEqual(self.calls(), [])
        self.run_installer("--lsp")
        self.assertEqual(self.calls(), ["gopls||off|"])
        self.run_installer("--check", "--lsp")
        self.assertFalse((self.bin / "godoc").exists())

    def test_complete_install_repeat_and_command_exposure(self):
        self.env.update(GOFLAGS="-mod=vendor", GOWORK="/not/the/project", GOOS="windows")
        self.run_installer()
        first = self.calls()
        self.assertEqual(len(first), 24)
        self.assertTrue(all(line.endswith("||off|") for line in first))
        self.assertTrue((self.home / "bin/godoc").is_symlink())
        self.assertTrue((self.home / "bin/goimports").is_symlink())
        self.run_installer()
        self.run_installer("--check")
        self.assertEqual(self.calls(), first)

    def test_optional_failure_keeps_lsp_and_successful_tools_and_retries_only_missing(self):
        self.env["NITRO_TEST_FAIL"] = "godoc"
        self.run_installer(ok=False)
        self.assertTrue((self.bin / "gopls").exists())
        self.assertTrue((self.bin / "goimports").exists())
        self.assertFalse((self.bin / "godoc").exists())
        self.env.pop("NITRO_TEST_FAIL")
        before = len(self.calls())
        self.run_installer()
        self.assertEqual(self.calls()[before:], ["godoc||off|"])

    def test_existing_user_command_is_kept(self):
        user = self.home / "bin"
        user.mkdir()
        command = user / "godoc"
        command.write_text("#!/bin/sh\nexit 0\n")
        command.chmod(0o755)
        self.run_installer()
        self.assertFalse(command.is_symlink())
        self.assertNotIn("godoc||off|", self.calls())

    def test_concurrent_installs_share_the_lock(self):
        processes = [subprocess.Popen(["/bin/bash", str(INSTALLER)], env=self.env,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) for _ in range(2)]
        for process in processes:
            _, error = process.communicate(timeout=20)
            self.assertEqual(process.returncode, 0, error.decode())
        self.assertEqual(len(self.calls()), 24)

    def test_bootstrap_rejects_an_invalid_archive_before_extracting(self):
        (self.fake / "go").unlink()
        self.write_command("curl", '#!/bin/bash\nprintf corrupted > "${@: -1}"\n')
        result = self.run_installer("--lsp", ok=False)
        self.assertIn("FAILED", result.stdout + result.stderr)
        self.assertFalse((self.bin / "go").exists())
        self.assertFalse((self.data / "nitro/go/go1.27.3").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
