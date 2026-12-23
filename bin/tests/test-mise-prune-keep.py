#!/usr/bin/python3
"""Tests for ~/bin/mise-prune-keep on a fake home and a fake mise."""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parent.parent / "mise-prune-keep"
loader = importlib.machinery.SourceFileLoader("mpk", str(SCRIPT))
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("mpk", loader))
loader.exec_module(mod)


class Prune(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(os.path.realpath(tmp.name))
        self.installs = self.home / ".local/share/mise/installs"
        self.proc = self.home / "proc"
        self.proc.mkdir()
        self.rows = {}
        self.age = 0

    def install(self, tool, *names):
        """Add install directories, oldest first."""
        for name in names:
            path = self.installs / tool / name
            path.mkdir(parents=True)
            self.age += 1
            os.utime(path, (self.age, self.age))
            self.rows.setdefault(tool, []).append(
                {"version": name.split("~")[0], "install_path": str(path)})

    def config(self, rel, text):
        path = self.home / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def removable(self, tool, keep=1):
        removable, *_ = mod.plan(self.home, [tool], keep, self.rows, self.rows, str(self.proc))
        return sorted(name for _, name, _ in removable)

    def test_newest_are_kept(self):
        self.install("doctl", "1.0.0", "1.1.0", "1.2.0")
        self.assertEqual(self.removable("doctl", keep=2), ["1.0.0"])

    def test_a_planted_pin_is_found_and_its_removal_is_noticed(self):
        self.install("awscli", "2.0.0", "2.1.0", "2.2.0")
        self.assertEqual(self.removable("awscli"), ["2.0.0", "2.1.0"])
        pin = self.config("src/a/.claude/worktrees/w/mise.toml", '[tools]\nawscli = "2.0.0"\n')
        self.assertEqual(self.removable("awscli"), ["2.1.0"])
        pin.unlink()
        self.assertEqual(self.removable("awscli"), ["2.0.0", "2.1.0"])

    def test_every_file_form_and_alias_counts(self):
        self.install("argocd", "1.0.0", "1.1.0", "2.0.0", "2.1.0", "3.0.0", "4.0.0")
        self.config("etc/.tool-versions", "argocd 1.0.0  # old\n")
        self.config("src/b/mise.lock", '[[tools.argocd]]\nversion = "1.1.0"\n')
        self.config("src/c/.mise.toml", '[tasks.x]\ntools = { "aqua:argoproj/argo-cd" = "2.0.0" }\n')
        self.config(".config/mise/conf.d/x.toml", '[tools]\nargocd = [{ version = "2.1.0" }]\n')
        self.assertEqual(self.removable("argocd"), ["3.0.0"])

    def test_prefix_and_latest_select_what_mise_would(self):
        self.install("doctl", "2.4.0", "2.4.1", "2.5.0", "3.0.0", "1.0.0")
        self.config("src/a/mise.toml", '[tools]\ndoctl = "2.4"\n')
        self.assertEqual(self.removable("doctl"), ["2.4.0", "2.5.0", "3.0.0"])
        self.config("src/b/mise.toml", '[tools]\ndoctl = "latest"\n')
        self.assertEqual(self.removable("doctl"), ["2.4.0", "2.5.0"])

    def test_an_unreadable_request_keeps_every_version(self):
        self.install("grok", "1.0.0", "1.1.0", "1.2.0")
        self.config("src/a/mise.toml", '[tools]\ngrok = "{{ env.V }}"\n')
        self.assertEqual(self.removable("grok"), [])
        self.config("src/a/mise.toml", '[tools\ngrok = "1.0.0"\n')
        self.assertEqual(self.removable("grok"), [])

    def test_a_dangling_config_link_blocks_nothing(self):
        self.install("grok", "1.0.0", "1.1.0")
        (self.home / "mise.toml").symlink_to(self.home / "gone.toml")
        self.assertEqual(self.removable("grok"), ["1.0.0"])

    def test_one_directory_of_a_version_at_a_time(self):
        self.install("pi", "1.0.0~aube~aa", "1.0.0~aube~bb", "1.1.0~aube~cc")
        self.config("src/a/mise.toml", '[tools]\npi = "1.0.0"\n')
        self.assertEqual(self.removable("pi"), ["1.0.0~aube~aa"])

    def test_a_directory_in_use_or_linked_is_kept(self):
        self.install("opencode", "1.0.0", "1.1.0", "1.2.0", "1.3.0")
        process = self.proc / "42"
        process.mkdir()
        (process / "exe").symlink_to("/usr/bin/node")
        (process / "cwd").symlink_to(self.home)
        (process / "cmdline").write_text(f"node\0{self.installs}/opencode/1.0.0/bin/opencode\0")
        (process / "maps").write_text("")
        (self.installs / "opencode/global").symlink_to("1.1.0")
        self.assertEqual(self.removable("opencode"), ["1.2.0"])

    def test_hard_links_count_only_when_all_go(self):
        self.install("doctl", "1.0.0", "1.1.0")
        big = self.installs / "doctl/1.0.0/bin"
        big.write_bytes(b"x" * (3 << 20))
        item = ("doctl", "1.0.0", str(big.parent))
        self.assertEqual(mod.freed_mib([mod.inodes(item, self.home)]), 3)
        os.link(big, self.home / "store")
        self.assertEqual(mod.freed_mib([mod.inodes(item, self.home)]), 0)

    def run_main(self, args, fail=()):
        calls = []

        def mise(*command):
            if command[0] == "ls":
                return json.dumps(self.rows)
            calls.append(command[-1])
            if command[-1] in fail:
                raise RuntimeError("uninstall broke")
            return ""

        out = io.StringIO()
        with (patch.object(mod, "mise", mise), patch.object(mod.Path, "home", return_value=self.home),
              contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO())):
            code = mod.main(args)
        return code, calls, out.getvalue()

    def test_run_removes_only_listed_tools_goes_on_after_a_failure_and_logs(self):
        self.install("doctl", "1.0.0", "1.1.0", "1.2.0")
        self.install("node", "20.0.0", "22.0.0")
        (self.home / ".local/state/mise").mkdir(parents=True)
        log = self.home / ".local/state/mise/prune.log"

        code, calls, out = self.run_main(["--keep", "1", "--dry-run"])
        self.assertEqual((code, calls, log.exists()), (0, [], False))
        self.assertIn("would remove 2 version directories", out)

        code, calls, out = self.run_main(["--keep", "1"], fail=("doctl@1.0.0",))
        self.assertEqual(code, 1)
        self.assertEqual(sorted(calls), ["doctl@1.0.0", "doctl@1.1.0"])
        line = log.read_text()
        self.assertEqual(line.count("\n"), 1)
        self.assertRegex(line, r"removed 1 version directories, \d+ MiB.*failed 1.*doctl@1\.1\.0$")

    def test_another_tool_is_report_only(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            mod.main(["--tool", "node"])


if __name__ == "__main__":
    unittest.main()
