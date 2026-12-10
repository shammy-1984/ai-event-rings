"""The set-up rule, as every helper keeps it, with made-up data only. Python's own library only, so
these run under Python 3.9 and the newest alike:

    python -m unittest discover -s <helpers>/tests -t <helpers>/tests

The plugin is set up while `set-up.json` is in its data folder. With no such file, each helper,
run the way Claude Code, Codex, the status line or the plugin's host half runs it, leaves the data
folder as it was: a folder that was not there stays away, and one that was keeps every byte. With
the file taken away between a write and the helper's look after it (the way back, racing), the
written file is gone after. Each test has a temporary data folder of its own (TERN_CONFIG_DIR, or
the data folder named on the command line), and each run of a helper as its own process gets a
temporary home folder too, so no test reads into or writes a person's own Tern.
"""

from __future__ import annotations

import builtins
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
HELPERS = Path(__file__).resolve().parent.parent
MARKER = "set-up.json"
REPORT_KEYS = {"python", "python_path", "shell_env", "claude_config_dir", "codex_home", "claude",
               "codex", "nvidia", "font", "status_line", "tern", "claude_by", "codex_by"}
DROPPED = ("TERN_", "CLAUDE", "CODEX", "ANTHROPIC")


def load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, HELPERS / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def snapshot(folder: Path):
    """Every file and folder under `folder` with its bytes (None for a folder), or None when the
    folder is not there."""
    if not folder.exists():
        return None
    return {p.relative_to(folder).as_posix(): (None if p.is_dir() else p.read_bytes())
            for p in sorted(folder.rglob("*"))}


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="set-up-rule-test-"))
        self.home = self.tmp / "home"
        for sub in ("", "AppData/Roaming", "AppData/Local", ".local/state"):
            (self.home / sub).mkdir(parents=True, exist_ok=True)
        self.cfg = self.tmp / "cfg"
        self.data = self.cfg / "plugin-data" / "ai-event-rings"

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def env(self, **extra) -> dict:
        """This process's environment less every Tern, Claude Code and Codex variable, a made-up
        home, and the data folder's TERN_CONFIG_DIR."""
        env = {k: v for k, v in os.environ.items() if not k.upper().startswith(DROPPED)}
        env.update({"HOME": str(self.home), "USERPROFILE": str(self.home),
                    "APPDATA": str(self.home / "AppData" / "Roaming"),
                    "LOCALAPPDATA": str(self.home / "AppData" / "Local"),
                    "XDG_STATE_HOME": str(self.home / ".local" / "state"),
                    "TERN_CONFIG_DIR": str(self.cfg)})
        env.update(extra)
        return env

    def run_py(self, file: str, args=(), stdin: bytes = b"", env=None):
        return subprocess.run([sys.executable, "-I", "-B", str(HELPERS / file), *args],
                              input=stdin, env=env or self.env(), capture_output=True, timeout=60)

    def own_folder(self):
        """A data folder that holds only a person's own file, nothing set up."""
        self.data.mkdir(parents=True)
        (self.data / "private.json").write_text('{"header": "MADE-UP"}', encoding="utf-8")

    def plant(self):
        self.data.mkdir(parents=True, exist_ok=True)
        (self.data / MARKER).write_text('{"format":1,"at":0}', encoding="ascii")


def event(name: str, **kw) -> bytes:
    base = {"hook_event_name": name, "session_id": "s-made-up", "cwd": "/made-up/demo-garden",
            "tool_name": "Bash", "tool_use_id": "u1", "tool_input": {"command": "made-up"}}
    base.update(kw)
    return json.dumps(base).encode("utf-8")


class NothingSetUp(Base):
    """No set-up.json: each helper's run leaves the data folder as it was."""

    def each_way(self, run):
        """`run()` with no data folder, then with a folder holding only a person's own file."""
        run()
        self.assertIsNone(snapshot(self.data), "a data folder was made")
        self.assertFalse(self.cfg.exists(), "a folder was made")
        self.own_folder()
        before = snapshot(self.data)
        run()
        self.assertEqual(snapshot(self.data), before)

    def test_ring_helper_as_claude_code_and_codex_run_it(self):
        env = self.env(TERN_PANE="7")

        def run():
            for name in ("PreToolUse", "PermissionRequest", "PostToolUse", "Stop"):
                res = self.run_py("ring_helper.py", stdin=event(name), env=env)
                self.assertEqual((res.returncode, res.stdout, res.stderr), (0, b"", b""))
            res = self.run_py("ring_helper.py", ("--codex",), event(
                "PostModelRequest", token_usage={"total_tokens": 42}), env)
            self.assertEqual(res.returncode, 0)

        self.each_way(run)

    def test_append_as_the_rings_tab_runs_it(self):
        line = json.dumps({"t": time.time(), "pane": 4, "kind": "shell", "phase": "start",
                           "tool": "Run", "arg": "ls"}).encode("utf-8")

        def run():
            res = self.run_py("append.py", (str(self.data / "calls.jsonl"),), line,
                              self.env(PATH=str(self.tmp / "empty")))
            self.assertEqual(res.returncode, 0, res.stderr)

        self.each_way(run)

    def test_vitals_reader_as_the_host_half_runs_it(self):
        disk = self.tmp / "disk"
        disk.mkdir()
        rows = json.dumps({"rows": [{"name": "Scratch", "kind": "disk", "path": str(disk)},
                                    {"name": "Gone", "kind": "disk",
                                     "path": str(self.tmp / "no-such-disk")}]}).encode("utf-8")

        def run():
            for stdin in (rows, b"not json"):
                res = self.run_py("vitals_helper.py", (str(self.data),), stdin)
                self.assertEqual(res.returncode, 0, res.stderr)

        self.each_way(run)

    def test_status_line_as_claude_code_runs_it(self):
        payload = json.dumps({"model": {"display_name": "Made-up"},
                              "context_window": {"total_input_tokens": 61000,
                                                 "context_window_size": 200000},
                              "rate_limits": {"seven_day": {"used_percentage": 22}}})

        def run():
            res = self.run_py("status_line.py", stdin=payload.encode("utf-8"),
                              env=self.env(TERN_PANE="7"))
            self.assertEqual(res.returncode, 0)
            self.assertIn("context 30%", res.stdout.decode("utf-8"))

        self.each_way(run)

    def test_doctor_prints_its_report_and_writes_nothing(self):
        def run():
            res = self.run_py("doctor.py", (str(self.data),))
            self.assertEqual(res.returncode, 0, res.stderr)
            report = json.loads(res.stdout.decode("utf-8").strip().splitlines()[-1])
            self.assertEqual(set(report), REPORT_KEYS)
            self.assertEqual(report["python"], "%d.%d" % sys.version_info[:2])

        self.each_way(run)

    def test_doctor_writes_the_report_it_prints_once_set_up(self):
        self.plant()
        res = self.run_py("doctor.py", (str(self.data),))
        self.assertEqual(res.returncode, 0, res.stderr)
        printed = json.loads(res.stdout.decode("utf-8").strip().splitlines()[-1])
        written = json.loads((self.data / "doctor.json").read_text(encoding="utf-8"))
        self.assertEqual(written, printed)
        self.assertEqual(set(written), REPORT_KEYS)
        self.assertEqual(sorted(p.name for p in self.data.iterdir()), ["doctor.json", MARKER])


class GoneBeforeTheLook(Base):
    """set-up.json taken away the moment a write lands: the file written is gone after, and the
    data folder holds nothing of the helper's."""

    def setUp(self):
        super().setUp()
        self.plant()
        self.real_replace = os.replace
        self.real_open = builtins.open

    def vanish(self):
        try:
            (self.data / MARKER).unlink()
        except FileNotFoundError:
            pass

    def replace_after_vanish(self, src, dst, *a, **kw):
        if Path(dst).parent == self.data:
            self.vanish()
        return self.real_replace(src, dst, *a, **kw)

    def open_after_vanish(self, file, mode="r", *a, **kw):
        if "a" in mode and Path(file).parent == self.data:
            self.vanish()
        return self.real_open(file, mode, *a, **kw)

    def left(self):
        return sorted(p.name for p in self.data.iterdir())

    def test_vitals_readings_and_state(self):
        vitals = load("vitals_race", "vitals_helper.py")
        with mock.patch("os.replace", self.replace_after_vanish):
            vitals.write_entries(self.data, {"Scratch": {"value": 1, "unit": "B", "read": 1}})
        self.assertEqual(self.left(), [])
        self.plant()
        with mock.patch("os.replace", self.replace_after_vanish):
            vitals.write_json(self.data / "vitals-state.json", {"rows": {}})
        self.assertEqual(self.left(), [])

    def test_vitals_log(self):
        vitals = load("vitals_log_race", "vitals_helper.py")
        with mock.patch.object(vitals, "open", self.open_after_vanish, create=True):
            vitals.log(self.data, "a made-up line")
        self.assertEqual(self.left(), [])

    def test_status_line_readings(self):
        line = load("status_line_race", "status_line.py")
        payload = {"context_window": {"total_input_tokens": 61000, "context_window_size": 200000}}
        with mock.patch.dict(os.environ, {"TERN_PANE": "7", "TERN_CONFIG_DIR": str(self.cfg)}), \
                mock.patch("os.replace", self.replace_after_vanish):
            line.write(payload)
        self.assertEqual(self.left(), [])

    def test_doctor_report(self):
        doctor = load("doctor_race", "doctor.py")
        with mock.patch("os.replace", self.replace_after_vanish):
            doctor.write_report(self.data, {"python": "3.12"})
        self.assertEqual(self.left(), [])

    def test_calls_born_and_trim(self):
        ap = load("append_race", "append.py")
        calls = self.data / "calls.jsonl"
        real_append = ap.append

        def append_after_vanish(path, data):
            self.vanish()
            return real_append(path, data)

        line = {"t": time.time(), "pane": 4, "kind": "shell", "phase": "end"}
        with mock.patch.object(ap, "append", append_after_vanish):
            ap.append_locked(calls, ap.encode(line))
        self.assertEqual(self.left(), [])
        self.plant()
        with mock.patch("os.replace", self.replace_after_vanish):
            ap.born_note(self.data, "4", None, time.time())
        self.assertEqual(self.left(), [])
        self.plant()
        old = time.time() - 7200
        calls.write_bytes(ap.encode(dict(line, t=old)) + ap.encode(line))
        with mock.patch("os.replace", self.replace_after_vanish):
            ap.trim(calls)
        self.assertEqual(self.left(), [])

    def test_ring_helper_every_file(self):
        rh = load("ring_helper_race", "ring_helper.py")
        rh.append_module().run_cut = lambda argv, cut_s, env=None: None  # no Tern answers
        env = {"TERN_CONFIG_DIR": str(self.cfg), "TERN_PANE": "7"}
        ask = json.loads(event("PermissionRequest"))
        with mock.patch("os.replace", self.replace_after_vanish):
            rh.handle(ask, env)  # the frame's state file first, then the calls file
        self.assertEqual(self.left(), [])
        self.plant()
        with mock.patch("os.replace", self.replace_after_vanish):
            rh.handle(json.loads(event("PreToolUse", tool_use_id="u2")), env)  # the starts file
        self.assertEqual(self.left(), [])
        self.plant()
        real_append = rh.append_module().append

        def append_after_vanish(path, data):
            self.vanish()
            return real_append(path, data)

        with mock.patch.object(rh.append_module(), "append", append_after_vanish):
            self.assertFalse(rh.write_line(env, {"t": time.time(), "pane": 7, "kind": "claude",
                                                 "phase": "end"}))
        self.assertEqual(self.left(), [])
        self.plant()
        with mock.patch.object(rh, "open", self.open_after_vanish, create=True):
            rh.log(env, "a made-up line")
        self.assertEqual(self.left(), [])


if __name__ == "__main__":
    unittest.main()
