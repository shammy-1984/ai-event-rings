"""The ring helper's own tests, with made-up events only. Python's own library only, so they run
under Python 3.9 and the newest alike:

    python -m unittest discover -s <helpers>/tests -t <helpers>/tests

Each test gives the helper a data folder of its own (TERN_CONFIG_DIR in a temporary folder), set
up as a person's first choice leaves it (`set-up.json` there), and judges by what lands in the
calls file. A data folder with nothing set up is test_set_up_rule.py's. The real file runs as its own process where the process
matters (outside a pane, a missing neighbor, the hour's cut); the tick and the frame are judged by
the `tern` calls the helper makes, with Tern itself stood in for.
"""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HELPERS = Path(__file__).resolve().parent.parent
HELPER = HELPERS / "ring_helper.py"
APPEND = HELPERS / "append.py"


def load(name: str, path: Path):
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class FakeTern:
    """Stands in for `tern`: answers `ls --json` with one rings block and the panes, and keeps
    every call it gets."""

    def __init__(self, rings="900", panes=("7",), folder="/made-up/demo-garden"):
        self.calls = []
        self.daemons = []  # the daemon each call was sent to
        self.rings = rings
        blocks = [{"id": int(p), "title": "chat", "cwd": folder} for p in panes]
        if rings:
            blocks.append({"id": int(rings), "title": "rings", "program": "ai-event-rings.rings"})
        self.listing = {"sessions": [{"tabs": [{"id": 1, "name": "work", "blocks": blocks}]}]}

    def __call__(self, argv, cut_s, env=None):
        words = list(argv[1:])
        self.calls.append(words)
        self.daemons.append((env or {}).get("TERN_DAEMON_SOCKET"))
        if words[:2] == ["ls", "--json"]:
            return json.dumps(self.listing)
        if words[:1] == ["send"]:
            return "" if words[1] == self.rings else None
        return ""

    def sends(self):
        return [w for w in self.calls if w[:1] == ["send"]]

    def frames(self):
        return [w for w in self.calls if w[:1] == ["ctl"]]


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ring-helper-test-"))
        self.cfg = self.tmp / "cfg"
        self.data = self.cfg / "plugin-data" / "ai-event-rings"
        self.data.mkdir(parents=True)
        (self.data / "set-up.json").write_text('{"format":1,"at":0}', encoding="ascii")
        self.exe = self.tmp / ("tern.exe" if sys.platform == "win32" else "tern")
        self.exe.write_text("", encoding="ascii")
        self.env = {"TERN_CONFIG_DIR": str(self.cfg), "TERN_PANE": "7",
                    "TERN_PANE_SOCKET": str(self.tmp / "d.sock"), "TERN_EXE": str(self.exe),
                    "TERN_DAEMON_SOCKET": str(self.tmp / "another.sock")}
        self.rh = load("ring_helper_under_test", HELPER)
        self.tern = FakeTern()
        self.rh.append_module().run_cut = self.tern

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def lines(self):
        try:
            text = (self.data / "calls.jsonl").read_text(encoding="utf-8")
        except OSError:
            return []
        return [json.loads(x) for x in text.splitlines() if x.strip()]

    def event(self, name, **kw):
        base = {"hook_event_name": name, "session_id": "s-made-up", "cwd": "/made-up/demo-garden"}
        base.update(kw)
        return base


class TestClaude(Base):
    def test_start_and_end_give_two_lines_and_ticks(self):
        start = self.event("PreToolUse", tool_name="Bash", tool_use_id="c1",
                           tool_input={"command": "echo   made\nup " + "x" * 80})
        self.assertEqual(self.rh.handle(start, self.env), "start")
        end = self.event("PostToolUse", tool_name="Bash", tool_use_id="c1",
                         tool_input={"command": "echo made up"})
        self.assertEqual(self.rh.handle(end, self.env), "tick")
        got = self.lines()
        self.assertEqual([x.get("phase") for x in got], ["start", "end"])
        s, e = got
        self.assertEqual((s["kind"], s["pane"], s["id"], s["tool"]), ("claude", 7, "c1", "Bash"))
        self.assertEqual(s["arg"], ("echo made up " + "x" * 80)[:60])
        self.assertEqual((s["tab"], s["title"], s["tabid"]), ("work", "chat", "1"))
        self.assertEqual(e["project"], "demo-garden")
        self.assertIs(e["ok"], True)
        self.assertGreaterEqual(e["secs"], 0.0)
        self.assertEqual(e["tokens"], 0)
        self.assertEqual(self.tern.sends(), [["send", "900", "keys", "t"]] * 2)
        # every call goes to the pane's own daemon, even with another named in the environment
        self.assertEqual(set(self.tern.daemons), {self.env["TERN_PANE_SOCKET"]})

    def test_failed_call_reads_not_ok_and_a_start_after_its_end_writes_nothing(self):
        end = self.event("PostToolUseFailure", tool_name="Read", tool_use_id="c2",
                         tool_input={"file_path": "/made-up/demo-garden/notes/a.txt"},
                         duration_ms=1530)
        self.rh.handle(end, self.env)
        late = self.event("PreToolUse", tool_name="Read", tool_use_id="c2")
        self.assertEqual(self.rh.handle(late, self.env), "start ended")
        got = self.lines()
        self.assertEqual(len(got), 1)
        self.assertIs(got[0]["ok"], False)
        self.assertEqual(got[0]["secs"], 1.5)
        self.assertEqual(got[0]["arg"], "notes/a.txt")

    def test_a_second_start_for_one_call_writes_once(self):
        start = self.event("PreToolUse", tool_name="Grep", tool_use_id="c3",
                           tool_input={"pattern": "made-up"})
        self.rh.handle(start, self.env)
        self.assertEqual(self.rh.handle(start, self.env), "start again")
        self.assertEqual(len(self.lines()), 1)

    def test_calls_off_for_a_running_start_only(self):
        self.assertEqual(self.rh.handle(self.event("Stop"), self.env), "nothing")
        self.rh.handle(self.event("PreToolUse", tool_name="Bash", tool_use_id="c4"), self.env)
        agent = self.event("PreToolUse", tool_name="Bash", tool_use_id="c5", agent_id="a1")
        self.rh.handle(agent, self.env)
        self.assertEqual(self.rh.handle(self.event("Stop", agent_id="a1"), self.env), "nothing")
        self.assertEqual(self.rh.handle(self.event("Stop"), self.env), "calls off")
        self.assertEqual(self.rh.handle(self.event("UserPromptSubmit"), self.env), "nothing")
        kinds = [x["kind"] for x in self.lines()]
        self.assertEqual(kinds.count("calls-off"), 1)
        self.assertIs(self.lines()[1].get("agent"), True)

    def test_frame_on_at_a_question_and_off_at_its_answer(self):
        ask = self.event("PermissionRequest", tool_name="Bash", tool_use_id="c6",
                         tool_input={"command": "made-up"})
        self.assertEqual(self.rh.handle(ask, self.env), "frame on")
        other = self.event("PostToolUse", tool_name="Read", tool_use_id="c7",
                           tool_input={"file_path": "x"})
        self.assertEqual(self.rh.handle(other, self.env), "tick")
        answer = self.event("PostToolUse", tool_name="Bash", tool_use_id="c6",
                            tool_input={"command": "made-up"})
        self.assertEqual(self.rh.handle(answer, self.env), "tick and frame off")
        frames = [x["frame"] for x in self.lines() if x["kind"] == "frame"]
        self.assertEqual(frames, ["on", "off"])
        self.assertEqual(self.tern.frames(),
                         [["ctl", "plugins", "run", "plugin.ai-event-rings.frame"]] * 2)
        self.assertFalse(list(self.data.glob("helper-frame-*.json")))

    def test_ask_tool_lights_the_frame_before_its_start_line(self):
        ask = self.event("PreToolUse", tool_name="AskUserQuestion", tool_use_id="c8",
                         tool_input={"questions": ["made-up"]})
        self.assertEqual(self.rh.handle(ask, self.env), "frame on and start")
        self.assertEqual([x["kind"] for x in self.lines()], ["frame", "claude"])
        self.assertEqual(self.rh.handle(self.event("Stop"), self.env), "calls off and frame off")

    def test_frame_off_at_a_batch_that_holds_the_call_and_at_idle(self):
        ask = self.event("PermissionRequest", tool_name="Bash", tool_use_id="c9")
        self.rh.handle(ask, self.env)
        batch = self.event("PostToolBatch", tool_calls=[{"tool_name": "Read",
                                                         "tool_use_id": "zz"}])
        self.assertEqual(self.rh.handle(batch, self.env), "nothing")
        batch["tool_calls"].append({"tool_name": "Bash", "tool_use_id": "c9"})
        self.assertEqual(self.rh.handle(batch, self.env), "frame off")
        self.rh.handle(ask, self.env)
        note = self.event("Notification", notification_type="permission_prompt")
        self.assertEqual(self.rh.handle(note, self.env), "nothing")
        idle = self.event("Notification", notification_type="idle_prompt")
        self.assertEqual(self.rh.handle(idle, self.env), "frame off")

    def test_tokens_rise_from_the_chat_record(self):
        record = self.tmp / "chat.jsonl"

        def reply(n_in, n_read, n_made, mid):
            return json.dumps({"type": "assistant", "message": {"id": mid, "usage": {
                "input_tokens": n_in, "cache_read_input_tokens": n_read,
                "cache_creation_input_tokens": n_made, "output_tokens": 9}}})

        record.write_text(reply(10, 1000, 90, "m1") + "\n"
                          + json.dumps({"type": "user", "message": {"content": "y" * 300000}})
                          + "\n", encoding="utf-8")
        end = self.event("PostToolUse", tool_name="Bash", tool_use_id="t1",
                         transcript_path=str(record))
        self.rh.handle(end, self.env)
        with record.open("a", encoding="utf-8") as fh:
            fh.write(reply(5, 1400, 20, "m2") + "\n")
            fh.write(json.dumps({"type": "assistant", "isSidechain": True, "message": {
                "usage": {"input_tokens": 99999}}}) + "\n")
            fh.write('{"type":"assistant","message":{"usage":{"input_tok')  # partial last line
        self.rh.handle(dict(end, tool_use_id="t2"), self.env)
        with record.open("a", encoding="utf-8") as fh:
            fh.write("\n" + reply(3, 200, 0, "m3") + "\n")  # after a compaction: it fell
        self.rh.handle(dict(end, tool_use_id="t3"), self.env)
        self.assertEqual([x["tokens"] for x in self.lines()], [1100, 325, 0])

    def test_tokens_0_with_no_record(self):
        end = self.event("PostToolUse", tool_name="Bash", tool_use_id="t4",
                         transcript_path=str(self.tmp / "none.jsonl"))
        self.rh.handle(end, self.env)
        self.assertEqual(self.lines()[0]["tokens"], 0)

    def test_record_read_stays_inside_its_time_on_a_big_record(self):
        record = self.tmp / "big.jsonl"
        filler = (json.dumps({"type": "user", "message": {"content": "z" * 5000}}) + "\n") * 2000
        record.write_text(json.dumps({"type": "assistant", "message": {"usage": {
            "input_tokens": 1, "cache_read_input_tokens": 2,
            "cache_creation_input_tokens": 3}}}) + "\n" + filler, encoding="utf-8")
        t0 = time.monotonic()
        got = self.rh.record_count(str(record))
        took = time.monotonic() - t0
        self.assertIsNone(got)  # the reply sits past the tail's limit: not read, never guessed
        self.assertLess(took, self.rh.RECORD_READ_S + 0.5)


class TestCodex(Base):
    def test_start_end_and_tokens(self):
        start = self.event("PreToolUse", tool_name="shell", tool_use_id="x1",
                           tool_input={"command": ["git", "status"]})
        self.assertEqual(self.rh.handle(start, self.env, codex=True), "start")
        patch = "*** Begin Patch\n*** Update File: /made-up/demo-garden/src/a.py\n+made-up line\n"
        end = self.event("PostToolUse", tool_name="apply_patch", tool_use_id="x1",
                         tool_input={"command": patch})
        self.assertEqual(self.rh.handle(end, self.env, codex=True), "tick")
        req = self.event("PostModelRequest", token_usage={"total_tokens": 500})
        self.assertEqual(self.rh.handle(req, self.env, codex=True), "tokens")
        self.assertEqual(self.rh.handle(dict(req, token_usage={"total_tokens": 500}), self.env,
                                        codex=True), "nothing")
        self.rh.handle(dict(req, token_usage={"total_tokens": 800}), self.env, codex=True)
        self.rh.handle(dict(req, token_usage={"total_tokens": None}), self.env, codex=True)
        got = self.lines()
        self.assertEqual([(x["kind"], x.get("phase")) for x in got],
                         [("codex", "start"), ("codex", "end"), ("codex-tokens", None),
                          ("codex-tokens", None)])
        self.assertEqual(got[0]["arg"], "git status")
        self.assertEqual(got[1]["arg"], "src/a.py")
        self.assertIs(got[1]["ok"], True)
        self.assertEqual(got[1]["tokens"], 0)
        self.assertEqual([x["tokens"] for x in got[2:]], [500, 300])
        self.assertNotIn("frame", [x["kind"] for x in got])

    def test_codex_never_lights_a_frame_and_stop_puts_calls_off(self):
        self.rh.handle(self.event("PermissionRequest", tool_name="shell"), self.env, codex=True)
        self.rh.handle(self.event("PreToolUse", tool_name="shell", tool_use_id="x2"), self.env,
                       codex=True)
        self.assertEqual(self.rh.handle(self.event("Stop"), self.env, codex=True), "calls off")
        self.assertEqual([x["kind"] for x in self.lines()], ["codex", "calls-off"])


class TestPlaces(Base):
    def test_project_is_the_chat_folder_name_on_each_system(self):
        p = self.rh.project_of
        self.assertEqual(p("C:\\made-up\\workspaces\\demo-garden", "win32"), "demo-garden")
        self.assertEqual(p("/home/made-up/workspaces/demo-garden/sub", "linux"), "sub")
        self.assertEqual(p("/Users/made-up/demo garden/", "darwin"), "demo garden")
        self.assertIsNone(p("C:\\", "win32"))
        self.assertIsNone(p("", "linux"))

    def test_data_folder_on_each_system(self):
        d = self.rh.data_dir
        tail = Path("plugin-data") / "ai-event-rings"
        self.assertEqual(d({"TERN_CONFIG_DIR": "/x/cfg"}, "linux"), Path("/x/cfg") / tail)
        self.assertEqual(d({"HOME": "/home/a"}, "linux"),
                         Path("/home/a/.local/state/tern") / tail)
        self.assertEqual(d({"HOME": "/home/a", "XDG_STATE_HOME": "/s"}, "linux"),
                         Path("/s/tern") / tail)
        self.assertEqual(d({"HOME": "/Users/a"}, "darwin"),
                         Path("/Users/a/Library/Application Support/Tern") / tail)
        self.assertEqual(d({"LOCALAPPDATA": "C:/L"}, "win32"), Path("C:/L/Tern") / tail)

    def test_kept_listing_of_this_tern_is_used_and_another_terns_is_not(self):
        self.rh.tern_id = lambda env: "tern-one"
        call = self.event("PostToolUse", tool_name="Bash", tool_use_id="k1")
        self.rh.handle(call, self.env)
        kept = json.loads((self.data / "helper-panes.json").read_text(encoding="utf-8"))
        self.assertEqual((kept["daemon"], kept["rings"]), ("tern-one", "900"))
        self.tern.calls.clear()
        self.rh.handle(dict(call, tool_use_id="k2"), self.env)
        self.assertEqual(self.tern.calls[0], ["send", "900", "keys", "t"])  # before any listing
        self.rh.tern_id = lambda env: "tern-two"
        self.tern.calls.clear()
        self.rh.handle(dict(call, tool_use_id="k3"), self.env)
        self.assertEqual(self.tern.calls[0], ["ls", "--json"])

    def test_no_rings_block_writes_the_line_and_pushes_nothing(self):
        self.tern.listing["sessions"][0]["tabs"][0]["blocks"].pop()
        self.rh.handle(self.event("PostToolUse", tool_name="Bash", tool_use_id="n1"), self.env)
        self.assertEqual(len(self.lines()), 1)
        self.assertEqual(self.tern.sends(), [])

    @unittest.skipIf(sys.platform == "win32", "a Unix socket file: a Mac and Linux only")
    def test_tern_id_from_the_socket_file_changes_when_tern_starts_again(self):
        ap = load("append_socket_test", APPEND)
        sock_path = str(self.tmp / "d.sock")
        s = socket.socket(socket.AF_UNIX)
        s.bind(sock_path)
        one = ap.tern_id({"TERN_PANE_SOCKET": sock_path})
        self.assertTrue(one.startswith("sock:"))
        self.assertTrue(ap.tern_alive(one))
        s.close()
        os.unlink(sock_path)
        self.assertFalse(ap.tern_alive(one))
        time.sleep(0.05)
        s2 = socket.socket(socket.AF_UNIX)
        s2.bind(sock_path)
        two = ap.tern_id({"TERN_PANE_SOCKET": sock_path})
        self.assertNotEqual(one, two)
        self.assertFalse(ap.tern_alive(one))
        s2.close()

    @unittest.skipIf(sys.platform == "win32", "a process group: a Mac and Linux only")
    def test_a_cut_call_ends_what_it_started(self):
        ap = load("append_cut_test", APPEND)
        mark = self.tmp / "child.pid"
        script = (f"import subprocess,sys,time; p=subprocess.Popen([sys.executable,'-c',"
                  f"'import time; time.sleep(30)']); open({str(mark)!r},'w').write(str(p.pid));"
                  f" time.sleep(30)")
        self.assertIsNone(ap.run_cut([sys.executable, "-c", script], 1.0))
        pid = int(mark.read_text())
        time.sleep(0.2)
        alive = True
        try:
            os.kill(pid, 0)
        except OSError:
            alive = False
        if alive:  # a zombie not reaped yet reads as alive: check its state
            state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True,
                                   text=True).stdout.strip()
            alive = bool(state) and not state.startswith("Z")
        self.assertFalse(alive)

    def test_tern_program_falls_back_to_the_pane_tern(self):
        ap = load("append_program_test", APPEND)
        old = dict(os.environ)
        try:
            os.environ["PATH"] = str(self.tmp / "empty")
            os.environ["TERN_EXE"] = str(self.exe)
            os.environ.pop("LOCALAPPDATA", None)
            self.assertEqual(ap.tern_program(), str(self.exe))
        finally:
            os.environ.clear()
            os.environ.update(old)


class TestProcess(Base):
    """The real file as its own process, as Claude Code and Codex start it."""

    def run_helper(self, env, event, folder=HELPERS, args=()):
        full = {k: v for k, v in os.environ.items() if not k.startswith("TERN_")}
        full.update(env)
        t0 = time.monotonic()
        res = subprocess.run([sys.executable, "-I", str(folder / "ring_helper.py"), *args],
                             input=json.dumps(event).encode("utf-8"), env=full,
                             capture_output=True, timeout=30)
        return res, time.monotonic() - t0

    def test_outside_a_pane_exits_at_once_and_writes_nothing(self):
        env = dict(self.env)
        del env["TERN_PANE"]
        res, took = self.run_helper(env, self.event("PostToolUse", tool_use_id="o1"))
        self.assertEqual(res.returncode, 0)
        self.assertEqual(sorted(p.name for p in self.data.iterdir()), ["set-up.json"])
        self.assertLess(took, 5.0)

    def test_a_pane_with_no_socket_writes_both_lines_and_reaches_no_tern(self):
        env = dict(self.env)
        del env["TERN_PANE_SOCKET"]
        for name in ("PreToolUse", "PostToolUse"):
            res, _ = self.run_helper(env, self.event(name, tool_name="Bash", tool_use_id="p1"))
            self.assertEqual((res.returncode, res.stdout, res.stderr), (0, b"", b""))
        self.assertEqual([x["phase"] for x in self.lines()], ["start", "end"])
        self.assertEqual(json.loads((self.data / "born.json").read_text())["7"]["daemon"], None)

    def test_codex_flag(self):
        env = dict(self.env)
        del env["TERN_PANE_SOCKET"]
        res, _ = self.run_helper(env, self.event("PostModelRequest",
                                                 token_usage={"total_tokens": 42}),
                                 args=("--codex",))
        self.assertEqual(res.returncode, 0)
        self.assertEqual(self.lines()[0]["kind"], "codex-tokens")

    def test_a_missing_neighbor_is_the_first_thing_the_log_names(self):
        alone = self.tmp / "alone"
        alone.mkdir()
        shutil.copy2(HELPER, alone / "ring_helper.py")
        res, _ = self.run_helper(self.env, self.event("PostToolUse", tool_use_id="m1"), alone)
        self.assertEqual(res.returncode, 0)
        text = (self.data / "helper-log.txt").read_text(encoding="utf-8")
        self.assertEqual(len(text.splitlines()), 1)
        self.assertIn("append.py is missing beside ring_helper.py", text)
        self.assertFalse((self.data / "calls.jsonl").exists())

    def test_the_hour_is_cut_on_this_python(self):
        old = time.time() - 7200
        (self.data / "calls.jsonl").write_text(
            json.dumps({"t": old, "pane": 3, "kind": "claude", "phase": "end"}) + "\n"
            + json.dumps({"t": old, "pane": 3, "kind": "frame", "frame": "on"}) + "\n",
            encoding="utf-8")
        env = dict(self.env)
        del env["TERN_PANE_SOCKET"]
        for n in (1, 2):
            res, _ = self.run_helper(env, self.event("PostToolUse", tool_name="Bash",
                                                     tool_use_id=f"h{n}"))
            self.assertEqual(res.returncode, 0)
        got = self.lines()
        self.assertEqual([x["kind"] for x in got], ["frame", "claude", "claude"])
        self.assertTrue((self.data / "born.json").exists())
        self.assertFalse((self.data / "helper-log.txt").exists())

    def test_append_keeps_its_command_line_for_the_rings_tab(self):
        calls = self.data / "calls.jsonl"
        full = {k: v for k, v in os.environ.items() if not k.startswith("TERN_")}
        full["PATH"] = str(self.tmp / "empty")
        line = json.dumps({"t": time.time(), "pane": 4, "kind": "shell", "phase": "start",
                           "tool": "Run", "arg": "ls"})
        res = subprocess.run([sys.executable, "-I", str(APPEND), str(calls), "--fill-tab"],
                             input=line.encode(), env=full, capture_output=True, timeout=30)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(json.loads(calls.read_text())["kind"], "shell")
        bad = subprocess.run([sys.executable, "-I", str(APPEND), str(calls)],
                             input=b'{"pane": 1}', env=full, capture_output=True, timeout=30)
        self.assertEqual(bad.returncode, 2)

    def test_append_imports_as_the_rings_tab_imports_it(self):
        code = ("import sys; sys.path.insert(0, sys.argv[1]); import append; "
                "print(callable(append.tern_program), callable(append.run_cut))")
        res = subprocess.run([sys.executable, "-I", "-B", "-c", code, str(HELPERS)],
                             capture_output=True, timeout=30)
        self.assertEqual(res.stdout.decode().split(), ["True", "True"])


if __name__ == "__main__":
    unittest.main()
