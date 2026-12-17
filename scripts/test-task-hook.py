"""Exercise Bellhop's task and usage hook subcommands in isolated fixture homes."""

import concurrent.futures
import json
import os
from pathlib import Path
import pty
import select
import shlex
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


HOOK = Path(sys.argv.pop(1)).resolve()

# Nothing here waits against a clock: a loaded scheduler can hold a process past any fixed bound.
# Every wait is on a state change, and scripts/hang-guard.sh, which scripts/test.sh runs this
# under, stops a real hang and names the test that never finished.


class TaskHookTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="bellhop-task-")
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.support = self.home / "Library/Application Support/Bellhop"
        self.launch = self.support / "launch"
        self.launch.mkdir(mode=0o700, parents=True)
        self.workspace = self.home / "checkout ' & space"
        self.workspace.mkdir()
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.env = {"BELLHOP_HOME": str(self.home), "CODEX_HOME": str(self.home / "codex"),
                    "HOME": str(self.home), "PATH": str(self.bin)}

    def invoke(self, *arguments, input=b"", env=None):
        return subprocess.run([HOOK, *arguments], input=input, capture_output=True,
                              env=env if env is not None else self.env, cwd=self.workspace)

    def spec(self, **changes):
        fields = dict(v=1, harness="claude", cwd=str(self.workspace), prompt="", created=time.time())
        fields.update(changes)
        token = str(uuid.uuid4()).upper()
        spec = self.launch / f"{token}.json"
        spec.write_text(json.dumps(fields), encoding="utf-8")
        spec.chmod(0o600)
        self.receipt(token).touch(mode=0o600)
        self.exit_file(token).touch(mode=0o600)
        return token, spec

    def receipt(self, token):
        return self.launch / f"{token}.receipt"

    def exit_file(self, token):
        return self.launch / f"{token}.exit"

    def assert_receipt(self, token, expected):
        receipt = self.receipt(token)
        self.assertEqual(receipt.stat().st_mode & 0o777, 0o600)
        self.assertEqual(receipt.read_text(encoding="utf-8"), expected)

    def fake_cli(self, name, program='#!/bin/sh\nprintf \'%s\\0\' "$PWD" "$#" "$@"\n'):
        tool = self.bin / name
        tool.write_text(program, encoding="utf-8")
        tool.chmod(0o700)
        return tool

    def test_argv_and_checkout_for_each_interactive_cli(self):
        prompt = 'Quote "double",\n$(touch should-not-run); `touch should-not-run` — café'
        for harness in ("claude", "codex"):
            with self.subTest(harness=harness):
                self.fake_cli(harness)
                token, spec = self.spec(harness=harness, prompt=prompt)
                result = self.invoke("launch", token)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.split(b"\0"),
                                 [os.fsencode(self.workspace.resolve()), b"1", prompt.encode(), b""])
                self.assertFalse(spec.exists())
                self.assert_receipt(token, "started")
                self.assertFalse((self.workspace / "should-not-run").exists())
                self.assertNotEqual(self.invoke("launch", token).returncode, 0)
                self.assert_receipt(token, "started")

    def test_model_and_effort_reach_each_cli_as_separate_arguments(self):
        prompt = "fix the build"
        cases = (("claude", "opus", "high", [b"5", b"--model", b"opus", b"--effort", b"high", prompt.encode()]),
                 ("claude", "claude-opus-5-5", None, [b"3", b"--model", b"claude-opus-5-5", prompt.encode()]),
                 ("claude", None, "max", [b"3", b"--effort", b"max", prompt.encode()]),
                 ("codex", "gpt-6.2-sol", "high",
                  [b"5", b"-m", b"gpt-6.2-sol", b"-c", b'model_reasoning_effort="high"', prompt.encode()]),
                 ("codex", "gpt-6.2-sol", None, [b"3", b"-m", b"gpt-6.2-sol", prompt.encode()]),
                 ("codex", None, "ultra", [b"3", b"-c", b'model_reasoning_effort="ultra"', prompt.encode()]))
        for harness, model, effort, expected in cases:
            with self.subTest(harness=harness, model=model, effort=effort):
                self.fake_cli(harness)
                changes = {key: value for key, value in (("model", model), ("effort", effort)) if value}
                token, _ = self.spec(harness=harness, prompt=prompt, **changes)
                result = self.invoke("launch", token)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.split(b"\0"),
                                 [os.fsencode(self.workspace.resolve()), *expected, b""])
                self.assert_receipt(token, "started")

    def test_a_bad_model_or_effort_is_refused_and_the_cli_never_runs(self):
        marker = self.home / "cli-ran"
        for harness in ("claude", "codex"):
            self.fake_cli(harness, f"#!/bin/sh\ntouch {shlex.quote(str(marker))}\n")
        for harness, changes in (
            ("claude", {"model": "--dangerously-skip-permissions"}),
            ("claude", {"model": "opus sonnet"}),
            ("claude", {"model": 'opus"'}),
            ("claude", {"model": ""}),
            ("claude", {"effort": "extreme"}),
            ("claude", {"effort": "High"}),
            ("codex", {"model": "-p"}),
            ("codex", {"model": "gpt\nx"}),
            ("codex", {"effort": 'high"\napproval_policy="never'}),
            ("codex", {"effort": "a" * 17}),
            ("codex", {"effort": ""}),
        ):
            with self.subTest(harness=harness, changes=changes):
                token, spec = self.spec(harness=harness, prompt="hello", **changes)
                result = self.invoke("launch", token)
                self.assertEqual(result.returncode, 1)
                self.assertIn(b"could not be read", result.stderr)
                self.assertFalse(spec.exists())
                # `request`, not empty: an empty receipt would mean the catch-all took the failure.
                self.assert_receipt(token, "request")
                self.assertFalse(marker.exists())

    def test_the_exit_status_is_left_in_the_exit_file_once(self):
        for status in (3, 130):
            with self.subTest(status=status):
                self.fake_cli("claude", f"#!/bin/sh\nexit {status}\n")
                token, _ = self.spec()
                self.assertEqual(self.invoke("launch", token).returncode, status)
                self.assert_receipt(token, "started")
                self.assertEqual(self.exit_file(token).read_text(encoding="utf-8"), str(status))
                self.assertEqual(self.exit_file(token).stat().st_mode & 0o777, 0o600)
        self.fake_cli("claude", "#!/bin/sh\nexit 0\n")
        token, _ = self.spec()
        self.assertEqual(self.invoke("launch", token).returncode, 0)
        self.assertEqual(self.exit_file(token).read_text(encoding="utf-8"), "")

    def test_an_exit_after_the_app_discarded_the_launch_creates_nothing(self):
        self.fake_cli("claude", "#!/bin/sh\nexit 3\n")
        token, _ = self.spec()
        self.exit_file(token).unlink()
        self.assertEqual(self.invoke("launch", token).returncode, 3)
        self.assertFalse(self.exit_file(token).exists())

    def test_empty_and_single_word_prompts(self):
        # Every single word stays a prompt, including subcommands missing from any list
        # (`claude purge` deletes a project's history; `codex delete` removes a thread).
        cases = (("codex", "", [b"0", b""]), ("codex", "hello", [b"1", b" hello", b""]),
                 ("codex", "exec", [b"1", b" exec", b""]), ("codex", "delete", [b"1", b" delete", b""]),
                 ("claude", "purge", [b"1", b" purge", b""]), ("claude", "fix it", [b"1", b"fix it", b""]))
        for harness, prompt, expected in cases:
            with self.subTest(harness=harness, prompt=prompt):
                self.fake_cli(harness)
                token, _ = self.spec(harness=harness, prompt=prompt)
                result = self.invoke("launch", token)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.split(b"\0")[1:], expected)

    def test_simultaneous_launch_consumes_exactly_once(self):
        self.fake_cli("claude")
        token, spec = self.spec()
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: self.invoke("launch", token), range(2)))
        self.assertEqual(sorted(item.returncode for item in results), [0, 1], results)
        self.assertEqual(sum(bool(item.stdout) for item in results), 1, results)
        self.assertFalse(spec.exists())
        self.assert_receipt(token, "started")

    def test_expired_invalid_and_missing_executable(self):
        for changes, message, receipt in (
            ({"created": time.time() - 300}, b"expired", "request"),
            ({"cwd": str(self.workspace / "deleted")}, b"folder is unavailable", "folder"),
            ({"prompt": "--dangerously-skip-permissions"}, b"prompt is invalid", "prompt"),
            ({"cwd": "relative"}, b"folder is unavailable", "folder"),
            ({"harness": "unexpected"}, b"could not be read", "request"),
            ({}, b"CLI not found", "missingCLI"),
        ):
            with self.subTest(changes=changes):
                token, spec = self.spec(**changes)
                result = self.invoke("launch", token)
                self.assertEqual(result.returncode, 1)
                self.assertIn(message, result.stderr)
                self.assertFalse(spec.exists())
                self.assert_receipt(token, receipt)
        self.assertIn(b"Invalid launch", self.invoke("launch", "../not-a-uuid").stderr)

    def test_symlink_and_unsafe_modes_are_rejected(self):
        token, spec = self.spec()
        original = self.home / "outside.json"
        spec.rename(original)
        spec.symlink_to(original)
        self.assertNotEqual(self.invoke("launch", token).returncode, 0)
        self.assertTrue(original.exists())
        self.assert_receipt(token, "")
        token, spec = self.spec()
        spec.chmod(0o644)
        self.assertNotEqual(self.invoke("launch", token).returncode, 0)
        self.assert_receipt(token, "")

    @unittest.skipIf(os.geteuid() == 0, "Root can change into a directory without search permission")
    def test_chdir_failure_is_reported_after_directory_validation(self):
        self.fake_cli("claude")
        folder = self.home / "no search permission"
        folder.mkdir(mode=0o600)
        self.addCleanup(folder.chmod, 0o700)
        self.assertTrue(folder.is_dir())
        token, spec = self.spec(cwd=str(folder))
        result = self.invoke("launch", token)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"Could not open the selected folder", result.stderr)
        self.assertFalse(spec.exists())
        self.assert_receipt(token, "folder")

    def test_relative_cli_discovery_and_bad_executable(self):
        cli = self.fake_cli("codex")
        cli.rename(self.workspace / "codex")
        token, _ = self.spec(harness="codex")
        result = self.invoke("launch", token, env={**self.env, "PATH": ".", "BELLHOP_CODEX": "./codex"})
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"CLI not found", result.stderr)
        self.assert_receipt(token, "missingCLI")
        for program in ("#!/definitely/missing/interpreter\n", "invalid executable contents\n"):
            with self.subTest(program=program):
                self.fake_cli("codex", program)
                token, _ = self.spec(harness="codex")
                result = self.invoke("launch", token)
                self.assertEqual(result.returncode, 1)
                self.assertIn(b"Could not start Codex", result.stderr)
                self.assert_receipt(token, "executable")

    def test_acknowledgement_precedes_exit_and_preserves_the_terminal_job(self):
        self.fake_cli("codex", """#!/usr/bin/python3
import os
import signal
import sys

assert all(os.isatty(fd) for fd in (0, 1, 2))
assert os.tcgetpgrp(0) == os.getpgrp()
assert os.environ["BELLHOP_TEST_INTERACTIVE"] == "fixture"
# os.write is unbuffered and takes no lock, so a signal landing inside another handler's
# output cannot hit print's "reentrant call" error on the buffered stdout.
signal.signal(signal.SIGINT, lambda *_: os.write(1, b"cli-interrupt\\n"))
signal.signal(signal.SIGCONT, lambda *_: os.write(1, b"cli-continued\\n"))
print("cli-ready", flush=True)
assert sys.stdin.readline() == "preserved input\\n"
sys.exit(23)
""")
        token, _ = self.spec(harness="codex")
        shell, terminal = pty.fork()
        if shell == 0:
            os.chdir(self.workspace)
            os.execve("/bin/zsh", ["/bin/zsh", "-f", "-i"],
                      {**self.env, "TERM": "dumb", "BELLHOP_TEST_INTERACTIVE": "fixture"})

        def read_until(marker):
            seen = b""
            while marker not in seen:
                select.select([terminal], [], [])
                data = os.read(terminal, 8192)
                self.assertTrue(data, (marker, seen))
                seen += data

        try:
            command = f"{shlex.quote(str(HOOK))} launch {token}\n"
            os.write(terminal, command.encode())
            read_until(b"cli-ready\r\n")
            while not self.receipt(token).stat().st_size:
                time.sleep(0.01)
            self.assert_receipt(token, "started")
            os.write(terminal, b"\x1a")
            read_until(b"suspended")
            os.write(terminal, b"fg\n")
            read_until(b"cli-continued\r\n")
            os.write(terminal, b"\x03")
            read_until(b"cli-interrupt\r\n")
            os.write(terminal, b"preserved input\nprintf 'fixture-status-%d\\n' $?\n")
            read_until(b"fixture-status-23\r\n")
        finally:
            os.close(terminal)
            try:
                os.kill(shell, signal.SIGHUP)
            except ProcessLookupError:
                pass
            os.waitpid(shell, 0)

    def test_claude_status_line_keeps_only_status_fields(self):
        payload = {"session_id": "fixture-session", "cwd": str(self.workspace), "cost": {"value": 1},
                   "rate_limits": {"five_hour": None,
                                   "seven_day": {"used_percentage": 67.2, "resets_at": time.time() + 3000}}}
        cache = self.support / "usage" / "claude.json"
        empty = self.invoke("statusline", input=b'{"model":{"display_name":"Claude"}}')
        self.assertEqual((empty.returncode, empty.stdout), (0, b""))
        self.assertFalse(cache.exists())
        result = self.invoke("statusline", input=json.dumps(payload).encode())
        self.assertEqual((result.returncode, result.stdout), (0, b"week 67% used\n"), result.stderr)
        contents = json.loads(cache.read_bytes())
        self.assertEqual(set(contents), {"windows", "seenAt"})
        self.assertEqual(contents["windows"][0]["minutes"], 10080)
        self.assertEqual(contents["windows"][0]["used"], 67.2)
        self.assertEqual(cache.stat().st_mode & 0o777, 0o600)
        boolean = self.invoke("statusline", input=b'{"rate_limits":{"five_hour":{"used_percentage":true}}}')
        self.assertEqual((boolean.returncode, boolean.stdout), (0, b""))
        self.assertEqual(json.loads(cache.read_bytes()), contents)

    def test_status_line_opt_in_and_undo_preserve_existing_settings(self):
        settings = self.home / ".claude" / "settings.json"
        settings.parent.mkdir()
        custom = {"statusLine": {"type": "command", "command": "my-status-line", "padding": 1},
                  "enabledPlugins": {"example": True}}
        settings.write_text(json.dumps(custom), encoding="utf-8")
        self.assertEqual(self.invoke("statusline-status").returncode, 2)
        self.assertEqual(self.invoke("statusline-install").returncode, 2)
        self.assertEqual(self.invoke("statusline-uninstall").returncode, 2)
        self.assertEqual(json.loads(settings.read_bytes()), custom)
        original = {"enabledPlugins": {"example": True}}
        settings.write_text(json.dumps(original), encoding="utf-8")
        self.assertEqual(self.invoke("statusline-status").returncode, 1)
        self.assertEqual(self.invoke("statusline-install").returncode, 0)
        self.assertEqual(self.invoke("statusline-status").returncode, 0)
        self.assertTrue(list(settings.parent.glob("settings.json.bellhop-backup-*")))
        changed = json.loads(settings.read_bytes())
        settings.write_text(json.dumps({**changed, "statusLine": custom["statusLine"]}), encoding="utf-8")
        self.assertEqual(self.invoke("statusline-uninstall").returncode, 2)
        settings.write_text(json.dumps(changed), encoding="utf-8")
        sample = b'{"rate_limits":{"five_hour":{"used_percentage":25}}}'
        cache = self.support / "usage" / "claude.json"
        self.assertEqual(self.invoke("statusline", input=sample).stdout, b"5h 25% used\n")
        self.assertTrue(cache.exists())
        self.assertEqual(self.invoke("statusline-uninstall").returncode, 0)
        self.assertEqual(json.loads(settings.read_bytes()), original)
        self.assertFalse(cache.exists())
        self.assertEqual(self.invoke("statusline", input=sample).stdout, b"")
        self.assertFalse(cache.exists())
        self.assertEqual(self.invoke("statusline-install").returncode, 0)
        self.assertEqual(self.invoke("statusline", input=sample).stdout, b"5h 25% used\n")


if __name__ == "__main__":
    unittest.main(verbosity=2)
