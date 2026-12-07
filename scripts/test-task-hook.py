"""Exercise Bellhop's task and usage hook subcommands in isolated fixture homes."""

import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


HOOK = Path(sys.argv.pop(1)).resolve()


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
        self.env = {"BELLHOP_HOME": str(self.home), "PATH": str(self.bin)}

    def invoke(self, *arguments, input=b"", env=None):
        return subprocess.run([HOOK, *arguments], input=input, capture_output=True,
                              env=env if env is not None else self.env, cwd=self.workspace, timeout=10)

    def spec(self, **changes):
        fields = dict(v=1, harness="claude", cwd=str(self.workspace), prompt="", created=time.time())
        fields.update(changes)
        token = str(uuid.uuid4()).upper()
        spec = self.launch / f"{token}.json"
        spec.write_text(json.dumps(fields), encoding="utf-8")
        spec.chmod(0o600)
        return token, spec

    def fake_cli(self, name):
        tool = self.bin / name
        tool.write_text('#!/bin/sh\nprintf \'%s\\0\' "$PWD" "$#" "$@"\n', encoding="utf-8")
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
                self.assertFalse((self.workspace / "should-not-run").exists())
                self.assertNotEqual(self.invoke("launch", token).returncode, 0)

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

    def test_expired_invalid_and_missing_executable(self):
        for changes, message in (
            ({"created": time.time() - 300}, b"expired"),
            ({"cwd": str(self.workspace / "deleted")}, b"folder is unavailable"),
            ({"prompt": "--dangerously-skip-permissions"}, b"prompt is invalid"),
            ({"cwd": "relative"}, b"folder is unavailable"),
            ({"harness": "unexpected"}, b"could not be read"),
            ({}, b"CLI not found"),
        ):
            with self.subTest(changes=changes):
                token, spec = self.spec(**changes)
                result = self.invoke("launch", token)
                self.assertEqual(result.returncode, 1)
                self.assertIn(message, result.stderr)
                self.assertFalse(spec.exists())
        self.assertIn(b"Invalid launch", self.invoke("launch", "../not-a-uuid").stderr)

    def test_symlink_and_unsafe_modes_are_rejected(self):
        token, spec = self.spec()
        original = self.home / "outside.json"
        spec.rename(original)
        spec.symlink_to(original)
        self.assertNotEqual(self.invoke("launch", token).returncode, 0)
        self.assertTrue(original.exists())
        token, spec = self.spec()
        spec.chmod(0o644)
        self.assertNotEqual(self.invoke("launch", token).returncode, 0)

    def test_relative_cli_discovery_and_bad_executable(self):
        cli = self.fake_cli("codex")
        cli.rename(self.workspace / "codex")
        token, _ = self.spec(harness="codex")
        result = self.invoke("launch", token, env={**self.env, "PATH": ".", "BELLHOP_CODEX": "./codex"})
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"CLI not found", result.stderr)
        cli.write_text("#!/definitely/missing/interpreter\n", encoding="utf-8")
        cli.chmod(0o700)
        token, _ = self.spec(harness="codex")
        result = self.invoke("launch", token)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"Could not start Codex", result.stderr)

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
