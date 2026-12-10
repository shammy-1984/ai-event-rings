"""The ring helper: the live lines of Claude Code and Codex, turned into the rings tab's calls.

Claude Code and Codex run it once per hook event, as one short process, every line `async` with
a time limit, so no tool call waits on Tern:

    <python> -I "<plugin folder>/helpers/ring_helper.py"            (Claude Code)
    <python> -I "<plugin folder>/helpers/ring_helper.py" --codex    (Codex)

It reads the event as JSON on standard input, and acts only inside a Tern pane (`TERN_PANE` a
whole number); anywhere else it exits at once, reading nothing and writing nothing.

What each event writes into `calls.jsonl` in the plugin's data folder, one JSON object per line:

- A call's start (`PreToolUse`): `{"t", "pane", "tab", "tabid", "title", "project", "kind",
  "phase": "start", "id", "tool", "arg"}`, plus `"agent": true` for a helper agent's call.
  `kind` is `claude` or `codex`, `id` the event's `tool_use_id`, `arg` one short line (`arg_of`).
- A call's end (`PostToolUse`, and Claude Code's `PostToolUseFailure`): the same fields with
  `"phase": "end"`, `"tokens"`, `"ok"` (false only for a failed Claude Code call) and `"secs"`
  (the end's time less its start's, one decimal; with no start kept, the event's own
  `duration_ms`, else 0).
- A turn that ended (`Stop`, `UserPromptSubmit`, and Claude Code's `PostToolBatch`):
  `{"t", "pane", "kind": "calls-off"}`, when the pane has a start with no end, under ten minutes
  old and not a helper agent's; a helper agent's own event writes none.
- Codex's `PostModelRequest`: `{"t", "pane", "tab", "tabid", "title", "project",
  "kind": "codex-tokens", "tokens"}`, the rise in that session's `token_usage.total_tokens`
  since its last request, when it rose.
- The orange frame, Claude Code only: `{"t", "pane", "kind": "frame", "frame": "on"}` when a chat
  asks (`PermissionRequest`, or `PreToolUse` for `AskUserQuestion`), then `"off"` at the answer:
  the end of the call it asked about, `UserPromptSubmit`, `Stop`, the `PostToolBatch` holding
  that call (a call answered No sends no other event), or `Notification` `idle_prompt`. Each is
  followed by `tern ctl plugins run plugin.ai-event-rings.frame`. A Codex pane has no frame.

After a call's line, one tick goes to the rings tab: `tern send <the rings block> keys t`, the
rings block found in `tern ls --json` by its program `ai-event-rings.rings`. The tab also reads
new lines of the file by itself, so a tick that does not arrive only draws later.

A call's project is the name of the folder its chat runs in (the event's `cwd`); with none, the
pane's own folder from `tern ls`.

A Claude Code call's tokens are the rise in its chat's context since that chat's last call line,
read from the chat's own record, whose path the event names (`transcript_path`): the newest
assistant reply's `usage`, its input, cache-read and cache-written tokens together. 0 when the
count fell (after a compaction) or cannot be read in time; never a guess, never below 0. Codex's
are read from Codex's own token count on `PostModelRequest`.

Kept in the data folder beside the calls file: `helper-starts.json` (each call's start until its
end), `helper-chats.json` (each chat's last count), `helper-panes.json` (the newest listing of
the panes, for the next call), `helper-frame-<pane>.json` (what a waiting chat asked about, as
digests only) and `helper-log.txt` (one plain line per failure). Every one of these, and the
calls file, is written only while the plugin is set up (`append.set_up`: `set-up.json` is in the
data folder), with the look after each write (`append.write_then_look`); no folder is made.

The listing kept for the next call belongs to one running Tern: on Windows the Tern process up
this process's own parent chain, on a Mac and Linux the daemon's socket file named in
`TERN_PANE_SOCKET` (`append.tern_id`). A listing of another Tern is never used.

Every `tern` call runs with a time limit and is ended whole at it, and the whole process ends at
DEADLINE_S, because an `async` hook is not cut by the program that runs it. Whatever happens the
exit code is 0, so the plugin never fails a tool call; a failure writes one plain line into
`helper-log.txt`, and a missing neighbor file is the first thing that line names.

Python's own library only, Python 3.9 or later, the same file on Windows, a Mac and Linux. Its
neighbor `append.py` is loaded by this file's own path, never through `sys.path`, so `-I` changes
nothing.
"""

from __future__ import annotations

import collections
import importlib.util
import json
import os
import re
import sys
import threading
import time
from pathlib import Path, PurePosixPath, PureWindowsPath

HERE = Path(__file__).resolve().parent
APPEND_FILE = HERE / "append.py"
PLUGIN_ID = "ai-event-rings"
RINGS_PROGRAM = "ai-event-rings.rings"  # the rings block's `program` in `tern ls --json`
FRAME_ACTION = "plugin.ai-event-rings.frame"

CALLS = "calls.jsonl"
LOG = "helper-log.txt"
STARTS = "helper-starts.json"
CHATS = "helper-chats.json"
KEPT = "helper-panes.json"
FRAME_STATE = "helper-frame-{pane}.json"

# A start is kept an hour, so an end that comes late still has its seconds; it runs on the rings
# for ten minutes at most, so a calls-off line counts only younger starts. An end that came
# before its start (both are async processes) is marked for a minute, so that start writes
# nothing.
START_KEEP_S = 3600.0
NO_END_S = 600.0
ENDED_KEEP_S = 60.0
CHATS_KEEP_S = 7 * 24 * 3600  # a chat's last count is kept a week after its last call
LOCK_WAIT_S = 0.5  # the starts record's and the chats record's lock folders
LOG_MAX = 64 * 1024  # the log keeps its newest half once it grows past this

ARG_MAX = 60  # a command's first 60 characters
COMMAND_KEYS = ("command",)
SEARCH_KEYS = ("pattern", "query")
PATH_KEYS = ("file_path", "notebook_path", "path")
PATCH_START = "*** Begin Patch"
PATCH_FILE = re.compile(r"^\*\*\* (?:Add|Update|Delete) File: *(.+?) *$", re.M)

# A Claude Code chat's record is read from its end, at most this much and for at most this long,
# for its newest reply's token count.
RECORD_TAIL_MAX = 4 * 1024 * 1024
RECORD_STEP = 64 * 1024
RECORD_READ_S = 1.0

# One deadline for the whole process. Its worst case: the listing (2 s) beside the frame's off
# line, then the record's read (1 s), the call line's write (its lock waits up to 2 s) and the
# tick (2 s): 7 s; the frame push (3 s) runs beside. 8 s holds it and stays under the line's own
# 10 s limit with Python's start before it. Every `tern` call is also capped at the deadline.
DEADLINE_S = 8.0
LINE_KEEP_S = 1.0  # the listing is given up this long before the deadline, so the line goes in
WRITE_GRACE_S = 1.5  # the deadline's exit waits this long for a write already under way
LS_CUT_S = 2.0  # `tern ls --json`
TICK_CUT_S = 2.0  # `tern send <rings> keys t`
FRAME_CUT_S = 3.0  # `tern ctl plugins run ...frame`, whose answer may never come

START_EVENT = "PreToolUse"
END_EVENTS = ("PostToolUse", "PostToolUseFailure")
ASK_EVENT = "PermissionRequest"
ASK_TOOL = "AskUserQuestion"
ANSWER_EVENTS = ("UserPromptSubmit", "Stop")
BATCH_EVENT = "PostToolBatch"
IDLE_EVENT, IDLE_TYPE = "Notification", "idle_prompt"
CLAUDE_OFF_EVENTS = (BATCH_EVENT, "Stop", "UserPromptSubmit")
CODEX_OFF_EVENTS = ("Stop", "UserPromptSubmit")
CODEX_TOKENS_EVENT = "PostModelRequest"

Place = collections.namedtuple("Place", "tab title project rings tabid",
                               defaults=(None, None, None, None, None))

_append = None
_deadline = None  # armed by main(); a test that imports this file keeps only each call's own cut
_writing = threading.Lock()  # held for each write; the deadline's exit waits on it


# ---------------------------------------------------------------- where things are


def pane_of(env) -> str | None:
    """`TERN_PANE` when it is a whole number above 0, else None."""
    value = env.get("TERN_PANE")
    if isinstance(value, str):
        value = value.strip()
        if value.isascii() and value.isdigit() and int(value) > 0:
            return value
    return None


def data_dir(env, platform: str | None = None) -> Path:
    """The plugin's data folder, as Tern gives it to the plugin: `<TERN_CONFIG_DIR>/plugin-data/
    ai-event-rings` where that is set, else under Tern's own state folder for the system:
    `%LOCALAPPDATA%\\Tern` on Windows, the folder `Tern` in the home folder's Library,
    Application Support, on a Mac, `$XDG_STATE_HOME/tern` (else `~/.local/state/tern`) on
    Linux."""
    platform = platform or sys.platform
    config = env.get("TERN_CONFIG_DIR")
    if config:
        return Path(config) / "plugin-data" / PLUGIN_ID
    home = env.get("HOME") or os.path.expanduser("~")
    if platform == "win32":
        local = env.get("LOCALAPPDATA") or os.path.join(os.path.expanduser("~"), "AppData",
                                                        "Local")
        state = Path(local) / "Tern"
    elif platform == "darwin":
        state = Path(home) / "Library" / "Application Support" / "Tern"
    else:
        xdg = env.get("XDG_STATE_HOME")
        state = (Path(xdg) if xdg else Path(home) / ".local" / "state") / "tern"
    return state / "plugin-data" / PLUGIN_ID


def set_up(folder: Path) -> bool:
    """`append.set_up`. With `append.py` missing, the same file test made here, so the log can
    still name the missing file while the plugin is set up."""
    try:
        return append_module().set_up(folder)
    except (OSError, ImportError):
        return (folder / "set-up.json").is_file()


def log(env, text: str) -> None:
    """One plain line into `helper-log.txt` in the data folder, only while the plugin is set up,
    with the look after the write; nothing raised."""
    folder = data_dir(env)
    path = folder / LOG
    if not set_up(folder):
        return
    try:
        line = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime()) + " " + " ".join(text.split())
        with open(path, "a", encoding="utf-8", newline="\n") as fh:
            fh.write(line + "\n")
        if path.stat().st_size > LOG_MAX:
            data = path.read_bytes()[-LOG_MAX // 2:]
            path.write_bytes(data[data.find(b"\n") + 1:])
    except OSError:
        pass
    if not set_up(folder):  # the look after the write
        try:
            path.unlink()
        except OSError:
            pass


def append_module():
    """The neighbor `append.py`, loaded once by this file's own path, no bytecode written."""
    global _append
    if _append is None:
        if not APPEND_FILE.is_file():
            raise FileNotFoundError(f"append.py is missing beside ring_helper.py in {HERE}")
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("ai_event_rings_append", APPEND_FILE)
        if spec is None or spec.loader is None:
            raise ImportError(f"append.py beside ring_helper.py in {HERE} cannot be loaded")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _append = module
    return _append


def project_of(folder: object, platform: str | None = None) -> str | None:
    """The project a chat's folder names: the folder's own name, read as a path of this system."""
    if not isinstance(folder, str) or not folder.strip():
        return None
    flavor = PureWindowsPath if (platform or sys.platform) == "win32" else PurePosixPath
    name = flavor(folder.strip()).name
    return name or None


# ---------------------------------------------------------------- Tern


def tern_program(env) -> str | None:
    """The `tern` program to run: the pane's own TERN_EXE, else `append.tern_program()`. None
    with no TERN_PANE_SOCKET, so a made-up TERN_PANE alone never reaches any Tern. On Windows a
    pane names Tern's launcher `tern.com`; `tern.exe` beside it answers the same, one process
    less, so it is started straight."""
    if not env.get("TERN_PANE_SOCKET"):
        return None
    exe = env.get("TERN_EXE")
    if exe and os.path.isfile(exe):
        if sys.platform == "win32" and Path(exe).name.lower() == "tern.com":
            straight = Path(exe).with_name("tern.exe")
            if straight.is_file():
                return str(straight)
        return exe
    return append_module().tern_program()


def run_cut(env, argv: list, cut_s: float) -> str | None:
    """`append.run_cut` with the pane's environment, never past the process's deadline. The call
    goes to the daemon that owns the pane: `tern` reads its daemon from TERN_DAEMON_SOCKET, else
    a default of its own, so it is set to the pane's TERN_PANE_SOCKET; a Tern started on another
    socket than the default is then still the one reached."""
    left = cut_s if _deadline is None else _deadline - time.monotonic() - 0.2
    run_env = dict(env)
    if env.get("TERN_PANE_SOCKET"):
        run_env["TERN_DAEMON_SOCKET"] = env["TERN_PANE_SOCKET"]
    return append_module().run_cut(argv, max(0.05, min(cut_s, left)), run_env)


def tern_id(env) -> str | None:
    """The running Tern that owns this pane (`append.tern_id`), or None outside a pane socket."""
    if not env.get("TERN_PANE_SOCKET"):
        return None
    try:
        return append_module().tern_id(env)
    except (OSError, AttributeError, ValueError):
        return None


def tab_id(tab) -> str | None:
    got = tab.get("id")
    if isinstance(got, bool) or not isinstance(got, (int, str)) or got == "":
        return None
    return str(got)


def places(env):
    """One `tern ls --json`: (the rings block's id or None, {block id: Place}), or None with no
    answer. The rings block is the first block whose program is the rings tab's, never one found
    by its title, which any program can set."""
    program = tern_program(env)
    if not program:
        return None
    out = run_cut(env, [program, "ls", "--json"], LS_CUT_S)
    try:
        listing = json.loads(out) if out else None
    except ValueError:
        listing = None
    if not isinstance(listing, dict):
        return None
    blocks = [(t, block)
              for session in listing.get("sessions") or [] if isinstance(session, dict)
              for t in session.get("tabs") or [] if isinstance(t, dict)
              for block in t.get("blocks") or [] if isinstance(block, dict)]
    rings = next((str(b.get("id")) for _t, b in blocks if b.get("program") == RINGS_PROGRAM),
                 None)
    found = {}
    for t, block in blocks:
        found.setdefault(str(block.get("id")), Place(t.get("name") or None,
                                                     block.get("title") or None,
                                                     project_of(block.get("cwd")), rings,
                                                     tab_id(t)))
    return rings, found


def kept(env, daemon: str | None):
    """The kept listing when it is this Tern's, else None."""
    if not daemon:
        return None
    try:
        doc = json.loads((data_dir(env) / KEPT).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(doc, dict) or doc.get("daemon") != daemon:
        return None
    if not isinstance(doc.get("places"), dict) or not (
            doc.get("rings") is None or isinstance(doc.get("rings"), str)):
        return None
    return doc


def kept_place(doc, pane: str):
    row = (doc or {}).get("places", {}).get(str(pane))
    if not (isinstance(row, list) and len(row) == 4
            and all(v is None or isinstance(v, str) for v in row)):
        return None
    return Place(row[0], row[1], row[2], doc.get("rings"), row[3])


def keep(env, daemon: str | None, listed, now: float) -> None:
    """Keep the newest listing for this Tern: a file beside it, then `os.replace`, only while the
    plugin is set up, with the look after the write."""
    if not daemon or listed is None:
        return
    rings, found = listed
    folder = data_dir(env)
    path = folder / KEPT
    tmp = path.with_name(f"{path.name}.{os.getpid()}")
    doc = {"daemon": daemon, "t": round(now, 3), "rings": rings,
           "places": {k: [p.tab, p.title, p.project, p.tabid] for k, p in found.items()}}
    with _writing:
        try:
            ap = append_module()
            if not ap.set_up(folder):
                return
            tmp.write_text(json.dumps(doc, separators=(",", ":")), encoding="utf-8")
            os.replace(tmp, path)
            ap.write_then_look(folder, path)
        except OSError:
            pass
        finally:
            try:
                tmp.unlink()
            except OSError:
                pass


def push_tick(env, rings: str | None) -> bool:
    """`tern send <rings> keys t`; True when Tern took it (an id that names no block exits 1)."""
    program = tern_program(env) if rings else None
    if not program:
        return False
    return run_cut(env, [program, "send", str(rings), "keys", "t"], TICK_CUT_S) is not None


def push_frame(env) -> None:
    """`tern ctl plugins run plugin.ai-event-rings.frame`."""
    program = tern_program(env)
    if program:
        run_cut(env, [program, "ctl", "plugins", "run", FRAME_ACTION], FRAME_CUT_S)


# ---------------------------------------------------------------- the calls file


def write_line(env, obj: dict, daemon: str | None = None, panes=None) -> bool:
    """One line into the calls file through append.py: checked, appended under the calls lock,
    the file cut to the hour when it needs it, then the born record (the pane's first line, the
    Tern that owns it; entries of a Tern that is gone, or of a pane not among `panes`, go).
    Nothing while the plugin is not set up: False, and nothing logged."""
    try:
        ap = append_module()
        line = ap.one_line(json.dumps(obj))
        folder = data_dir(env)
        if not ap.set_up(folder):
            return False
        path = folder / CALLS
        with _writing:
            if not ap.append_locked(path, ap.encode(line)):
                return False
            now = time.time()
            if ap.needs_trim(path, now):
                ap.trim(path, now)
            ap.born_note(folder, line.get("pane"), daemon, line["t"], panes)
        return True
    except (OSError, ValueError) as exc:
        log(env, f"a line was not written: {type(exc).__name__}: {exc}")
        return False


def note_born(env, daemon: str | None, panes) -> None:
    """The born record's drop only, after a listing read once the line was in."""
    if panes is None:
        return
    with _writing:
        try:
            append_module().born_note(data_dir(env), None, daemon, time.time(), panes)
        except (OSError, ValueError):
            pass


def record_change(env, name: str, change, keep_s: float, ended_s: float | None = None):
    """One read, change and replace of a record in the data folder under its own lock folder:
    `change(doc)` edits the dict in place and gives the answer. Entries past their time go first:
    `keep_s` after their `t`, or `ended_s` for an entry marked "ended". A record that is not
    there and stays empty takes no lock. None when the lock or the write failed, or the plugin is
    not set up (nothing is written then); the look follows the write."""
    ap = append_module()
    folder = data_dir(env)
    path = folder / name
    if not ap.set_up(folder):
        return None

    def fresh(doc: dict) -> dict:
        now = time.time()
        return {str(k): v for k, v in doc.items()
                if isinstance(v, dict) and isinstance(v.get("t"), (int, float))
                and now - v["t"] < (ended_s if v.get("ended") and ended_s else keep_s)}

    if not path.exists():
        doc: dict = {}
        answer = change(doc)
        if not doc:
            return answer
    lock = ap.lock_of(path)
    tmp = path.with_name(f"{path.name}.{os.getpid()}")
    with _writing:
        try:
            if not ap.take_lock(lock, LOCK_WAIT_S):
                return None
        except OSError:
            return None
        try:
            try:
                doc = json.loads(path.read_text(encoding="utf-8"))
                doc = fresh(doc) if isinstance(doc, dict) else {}
            except (OSError, ValueError):
                doc = {}
            answer = change(doc)
            if not doc:
                try:
                    path.unlink()
                except FileNotFoundError:
                    pass
            else:
                tmp.write_text(json.dumps(doc, separators=(",", ":")), encoding="utf-8")
                os.replace(tmp, path)
                if not ap.write_then_look(folder, path):
                    return None
            return answer
        except OSError:
            return None
        finally:
            try:
                tmp.unlink()
            except OSError:
                pass
            ap.drop_lock(lock)


# ---------------------------------------------------------------- a call's start and end


def kept_start(env, call_id: str, pane: str, agent: bool, now: float) -> str | None:
    """Keep a call's start: "new", "again" (kept already: one start line per call), "ended" (its
    end came first; that mark goes), None (no record)."""
    def change(doc: dict) -> str:
        have = doc.get(call_id)
        if have and have.get("ended"):
            del doc[call_id]
            return "ended"
        if have:
            return "again"
        doc[call_id] = {"t": round(now, 3), "pane": str(pane), "agent": bool(agent),
                        "off": False}
        return "new"

    return record_change(env, STARTS, change, START_KEEP_S, ENDED_KEEP_S)


def ended_start(env, call_id: object, now: float) -> float | None:
    """The kept start's time of the call that ended, taken out; None when none was kept, and
    then the end is marked, so a start that comes after it writes nothing."""
    if not isinstance(call_id, str) or not call_id:
        return None

    def change(doc: dict):
        have = doc.pop(call_id, None)
        if have and not have.get("ended"):
            return float(have["t"])
        doc[call_id] = {"t": round(now, 3), "ended": True}
        return None

    return record_change(env, STARTS, change, START_KEEP_S, ENDED_KEEP_S)


def put_out(env, pane: str, now: float) -> bool:
    """Mark the pane's running starts out (not a helper agent's, under NO_END_S old, not out
    already); True when there was one. A start put out keeps its time for a late end."""
    def change(doc: dict) -> bool:
        hit = [v for v in doc.values() if not v.get("ended") and v.get("pane") == str(pane)
               and not v.get("agent") and not v.get("off") and now - v["t"] < NO_END_S]
        for v in hit:
            v["off"] = True
        return bool(hit)

    return bool(record_change(env, STARTS, change, START_KEEP_S, ENDED_KEEP_S))


def one_short(text: str) -> str:
    return " ".join(text.split())


def from_project(path: str, cwd: object) -> str:
    """`path` from the chat's folder `cwd`, with forward slashes; a path outside it whole."""
    p = path.strip().replace("\\", "/")
    if isinstance(cwd, str) and cwd.strip():
        base = cwd.strip().replace("\\", "/").rstrip("/") + "/"
        fold = str.casefold if sys.platform == "win32" else str
        if fold(p).startswith(fold(base)) and len(p) > len(base):
            return p[len(base):]
    return p


def arg_of(tool_input: object, cwd: object) -> str:
    """The call's `arg`, one short line: a patch's first file from the chat's folder (never its
    lines), else the command's first ARG_MAX characters, else the search words (cut the same),
    else the file's path from the chat's folder; empty for a tool with none of these. Never a
    file's contents, a prompt or an address."""
    patch = tool_input.get("command") if isinstance(tool_input, dict) else tool_input
    if isinstance(patch, str) and PATCH_START in patch:
        found = PATCH_FILE.search(patch)
        return one_short(from_project(found.group(1), cwd)) if found else ""
    if not isinstance(tool_input, dict):
        return ""
    for key in COMMAND_KEYS:
        value = tool_input.get(key)
        if isinstance(value, list) and all(isinstance(v, str) for v in value):
            value = " ".join(value)  # Codex hands a command as its words
        if isinstance(value, str) and value.strip():
            return one_short(value)[:ARG_MAX]
    for key in SEARCH_KEYS:
        value = tool_input.get(key)
        if isinstance(value, str) and value.strip():
            return one_short(value)[:ARG_MAX]
    for key in PATH_KEYS:
        value = tool_input.get(key)
        if isinstance(value, str) and value.strip():
            return one_short(from_project(value, cwd))
    return ""


def call_fields(event: dict) -> dict:
    call_id = event.get("tool_use_id")
    tool = event.get("tool_name")
    return {"id": call_id if isinstance(call_id, str) and call_id else None,
            "tool": tool if isinstance(tool, str) else "",
            "arg": arg_of(event.get("tool_input"), event.get("cwd"))}


def base_line(kind: str, pane: str, where, event: dict, now: float) -> dict:
    return {"t": round(now, 3), "pane": int(pane), "tab": where.tab, "tabid": where.tabid,
            "title": where.title, "project": project_of(event.get("cwd")) or where.project,
            "kind": kind}


def start_line(kind: str, pane: str, where, event: dict, now: float) -> dict:
    line = {**base_line(kind, pane, where, event, now), "phase": "start", **call_fields(event)}
    if event.get("agent_id"):
        line["agent"] = True  # a helper agent's call: no calls-off line stops it
    return line


def secs_of(started: float | None, event: dict, now: float) -> float:
    if started is not None:
        return max(0.0, round(now - started, 1))
    ms = event.get("duration_ms")
    if isinstance(ms, (int, float)) and not isinstance(ms, bool) and ms >= 0:
        return round(ms / 1000.0, 1)
    return 0.0


def end_line(kind: str, pane: str, where, event: dict, tokens: int, now: float,
             secs: float) -> dict:
    return {**base_line(kind, pane, where, event, now), "tokens": tokens, "phase": "end",
            **call_fields(event), "ok": event.get("hook_event_name") != "PostToolUseFailure",
            "secs": secs}


# ---------------------------------------------------------------- tokens


def record_count(path: object) -> int | None:
    """A Claude Code chat's context from its own record (a JSON-lines file): the newest
    assistant reply's `usage`, its `input_tokens`, `cache_read_input_tokens` and
    `cache_creation_input_tokens` together. Read from the file's end, at most RECORD_TAIL_MAX
    bytes and for at most RECORD_READ_S; a partial last line, a helper agent's reply and a reply
    that counts 0 (a made-up error reply) are skipped. None when none is found in time."""
    if not isinstance(path, str) or not path:
        return None
    stop = time.monotonic() + RECORD_READ_S
    try:
        fh = open(path, "rb")
    except OSError:
        return None
    with fh:
        try:
            pos = fh.seek(0, os.SEEK_END)
        except OSError:
            return None
        carry, read = b"", 0
        while pos > 0 and read < RECORD_TAIL_MAX and time.monotonic() < stop:
            step = min(RECORD_STEP, pos)
            pos -= step
            fh.seek(pos)
            block = fh.read(step) + carry
            read += step
            lines = block.split(b"\n")
            carry = lines[0] if pos > 0 else b""
            for line in reversed(lines[1:] if pos > 0 else lines):
                got = usage_count(line)
                if got is not None:
                    return got
    return None


def usage_count(line: bytes) -> int | None:
    if b'"usage"' not in line or b'"assistant"' not in line:
        return None
    try:
        obj = json.loads(line)
    except ValueError:
        return None
    if not isinstance(obj, dict) or obj.get("type") != "assistant" or obj.get("isSidechain"):
        return None
    message = obj.get("message")
    usage = message.get("usage") if isinstance(message, dict) else None
    if not isinstance(usage, dict):
        return None
    total = 0
    for key in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"):
        value = usage.get(key, 0)
        if isinstance(value, bool) or not isinstance(value, int) or value < 0:
            return None
        total += value
    return total or None


def whole_tokens(event: dict) -> int | None:
    """Codex's `token_usage.total_tokens` when a whole number, 0 or above, else None."""
    usage = event.get("token_usage")
    total = usage.get("total_tokens") if isinstance(usage, dict) else None
    if isinstance(total, bool) or not isinstance(total, int) or total < 0:
        return None
    return total


def rise(env, key: object, count: int | None, now: float) -> int:
    """The rise in a chat's count since its last one, kept in `helper-chats.json` under its own
    lock: the whole count for a chat seen first, 0 when the count fell or did not move (the new
    count kept), 0 with no count, no chat or no lock (the kept count then stays, so the next rise
    carries it: nothing guessed, nothing counted twice)."""
    if not isinstance(key, str) or not key or count is None:
        return 0

    def change(doc: dict) -> int:
        last = doc.get(key)
        last_count = last.get("tokens") if isinstance(last, dict) else None
        doc[key] = {"tokens": count, "t": round(now, 3)}
        if isinstance(last_count, int) and not isinstance(last_count, bool):
            return max(0, count - last_count)
        return count

    got = record_change(env, CHATS, change, CHATS_KEEP_S)
    return got if isinstance(got, int) else 0


def chat_key(kind: str, event: dict) -> str | None:
    session = event.get("session_id")
    return f"{kind}:{session}" if isinstance(session, str) and session else None


# ---------------------------------------------------------------- the frame


def digest(value: object) -> str:
    import hashlib

    text = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True, default=str)
    return hashlib.sha256(text.encode("ascii")).hexdigest()[:16]


def asked(event: dict) -> dict:
    """What the chat asks about, kept as digests only, never the tool's input itself."""
    tool_input = event.get("tool_input")
    keys = {str(k): digest(v) for k, v in tool_input.items()} if isinstance(tool_input,
                                                                             dict) else {}
    use = event.get("tool_use_id")
    return {"tool": str(event.get("tool_name") or ""), "keys": keys,
            "use": use if isinstance(use, str) else None}


def answers(waiting, event) -> bool:
    """True when this finished call is the one asked about: the same tool_use_id when both have
    one, else the same tool with every input field asked about unchanged (an answer may add
    fields). No record: True."""
    if not isinstance(waiting, dict):
        return True
    use = event.get("tool_use_id")
    if waiting.get("use") and isinstance(use, str):
        return waiting["use"] == use
    if str(event.get("tool_name") or "") != waiting.get("tool"):
        return False
    tool_input = event.get("tool_input")
    if not isinstance(tool_input, dict):
        return not waiting.get("keys")
    have = {str(k): digest(v) for k, v in tool_input.items()}
    return all(have.get(k) == v for k, v in (waiting.get("keys") or {}).items())


def newest_frame(env, pane: str) -> str | None:
    """The pane's newest frame line's value, or None; a partial last line is skipped."""
    try:
        data = (data_dir(env) / CALLS).read_bytes()
    except OSError:
        return None
    value = None
    for line in data[:data.rfind(b"\n") + 1].splitlines():
        if b'"frame"' not in line:
            continue
        try:
            obj = json.loads(line)
        except ValueError:
            continue
        if isinstance(obj, dict) and obj.get("kind") == "frame" and str(obj.get("pane")) == pane:
            value = obj.get("frame")
    return value


def frame_line(pane: str, value: str, now: float) -> dict:
    return {"t": round(now, 3), "pane": int(pane), "kind": "frame", "frame": value}


def frame_on(env, pane: str, event: dict, now: float) -> None:
    """What the chat asks about kept (only while the plugin is set up, with the look after the
    write), then the frame's on line and its push."""
    folder = data_dir(env)
    state = folder / FRAME_STATE.format(pane=pane)
    tmp = state.with_name(f"{state.name}.{os.getpid()}")
    try:
        ap = append_module()
        if ap.set_up(folder):
            tmp.write_text(json.dumps(asked(event)), encoding="utf-8")
            os.replace(tmp, state)
            ap.write_then_look(folder, state)
    except OSError:
        pass
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass
    if write_line(env, frame_line(pane, "on", now), tern_id(env)):
        push_frame(env)


def frame_off(env, pane: str, event: dict, now: float, any_event: bool, push: bool = True,
              calls=None) -> bool:
    """Off when the pane's newest frame line is on and this event is the answer: any event
    (`any_event`), else this finished call or one of `calls` (a batch's). True when an off line
    went in; its push runs here unless `push` is False (the caller runs it beside)."""
    if newest_frame(env, pane) != "on":
        return False
    state = data_dir(env) / FRAME_STATE.format(pane=pane)
    if not any_event:
        try:
            waiting = json.loads(state.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            waiting = None
        tried = [event] if calls is None else [c for c in calls if isinstance(c, dict)]
        if not any(answers(waiting, c) for c in tried):
            return False
    if not write_line(env, frame_line(pane, "off", now), tern_id(env)):
        return False
    try:
        state.unlink()
    except OSError:
        pass
    if push:
        push_frame(env)
    return True


# ---------------------------------------------------------------- one road for every line


def beside(fn, *args):
    """Run `fn(*args)` in a thread of its own at once; the list gets its answer."""
    box: list = []

    def go() -> None:
        try:
            box.append(fn(*args))
        except Exception:  # noqa: BLE001 - the plugin never fails a tool call
            pass

    thread = threading.Thread(target=go, daemon=True)
    thread.start()
    return thread, box


def wait_beside(thread, cap_s: float, keep_s: float = 0.0) -> None:
    left = cap_s if _deadline is None else _deadline - keep_s - time.monotonic()
    thread.join(max(0.0, min(cap_s, left)))


def line_path(env, pane: str, event: dict, now: float, make, frame_check: bool):
    """A line and its tick, the one road for every call line: the pane's place from this Tern's
    kept listing at once, else from a listing started at once beside the rest; when
    `frame_check`, the frame's off line first when this call is the answer, its push beside; then
    `make(where)` gives the line, written, and the tick pushed. With the kept listing the listing
    runs after the push, to keep it fresh, and a kept rings id that names no block any more gets
    the tick again at the listed one. Returns (line written, frame put off)."""
    daemon = tern_id(env)
    fast = kept_place(kept(env, daemon), pane)
    lister, listed = beside(places, env) if fast is None else (None, [])
    off = frame_check and frame_off(env, pane, event, now, any_event=False, push=False)
    pusher = beside(push_frame, env)[0] if off else None
    if lister is not None:
        wait_beside(lister, LS_CUT_S + 1.0, keep_s=LINE_KEEP_S)
    got = listed[0] if listed else None
    where = fast or ((got[1].get(pane) or Place(rings=got[0])) if got else Place())
    line = make(where)
    wrote = line is not None and write_line(env, line, daemon,
                                            set(got[1]) if fast is None and got else None)
    pushed = wrote and push_tick(env, where.rings)
    if fast is not None:
        lister, listed = beside(places, env)
        wait_beside(lister, LS_CUT_S + 1.0, keep_s=LINE_KEEP_S)
        got = listed[0] if listed else None
        if wrote and not pushed and got and got[0] and got[0] != where.rings:
            push_tick(env, got[0])
        note_born(env, daemon, set(got[1]) if got else None)
    keep(env, daemon, got, now)
    if pusher is not None:
        wait_beside(pusher, FRAME_CUT_S + 1.0)
    return wrote, bool(off)


def off_tick(env) -> bool:
    """The calls-off line's tick: to the kept rings id first, else to the listed one."""
    rings = (kept(env, tern_id(env)) or {}).get("rings")
    if push_tick(env, rings):
        return True
    got = places(env)
    return bool(got and got[0] and got[0] != rings and push_tick(env, got[0]))


def calls_off(env, pane: str, now: float) -> bool:
    if not put_out(env, pane, now):
        return False
    return write_line(env, {"t": round(now, 3), "pane": int(pane), "kind": "calls-off"},
                      tern_id(env))


def start(env, kind: str, pane: str, event: dict, now: float, first=None) -> str:
    """A call's start: kept, then `first()` when given (the frame on), then its line and tick.
    Nothing for a start kept already or whose end came first; with no id, only `first()`."""
    lit = "frame on and " if first else ""
    call_id = call_fields(event)["id"]
    if call_id is None:
        if first:
            first()
        return lit + "no id"
    got = kept_start(env, call_id, pane, bool(event.get("agent_id")), now)
    if got in ("again", "ended"):
        return f"start {got}"
    if first:
        first()
    wrote, _ = line_path(env, pane, event, now,
                         lambda where: start_line(kind, pane, where, event, now), False)
    return lit + ("start" if wrote else "no line")


def end(env, kind: str, pane: str, event: dict, now: float) -> str:
    """A call's end: its line with its tokens and seconds, then the tick; for Claude Code the
    frame goes off first when this call is the answer."""
    claude = kind == "claude"

    def make(where):
        tokens = rise(env, chat_key(kind, event), record_count(event.get("transcript_path")),
                      now) if claude else 0
        secs = secs_of(ended_start(env, event.get("tool_use_id"), now), event, now)
        return end_line(kind, pane, where, event, tokens, now, secs)

    wrote, off = line_path(env, pane, event, now, make, frame_check=claude)
    return ("tick" if wrote else "no line") + (" and frame off" if off else "")


def codex_tokens(env, pane: str, event: dict, now: float) -> str:
    count = whole_tokens(event)
    if count is None:
        return "nothing"
    got = rise(env, chat_key("codex", event), count, now)
    if got <= 0:
        return "nothing"
    wrote, _ = line_path(env, pane, event, now,
                         lambda where: dict(base_line("codex-tokens", pane, where, event, now),
                                            tokens=got), False)
    return "tokens" if wrote else "no line"


def handle(event: object, env, codex: bool = False) -> str:
    """One event; returns what it did, in a few words, for the tests and the drive."""
    if not isinstance(event, dict):
        return "not an event"
    pane = pane_of(env)
    if pane is None:
        return "not a Tern pane"
    name = event.get("hook_event_name")
    now = time.time()
    if codex:
        if name == START_EVENT:
            return start(env, "codex", pane, event, now)
        if name == "PostToolUse":
            return end(env, "codex", pane, event, now)
        if name in CODEX_OFF_EVENTS:
            if not event.get("agent_id") and calls_off(env, pane, now):
                off_tick(env)
                return "calls off"
            return "nothing"
        if name == CODEX_TOKENS_EVENT:
            return codex_tokens(env, pane, event, now)
        return "nothing"
    if name == START_EVENT:
        # the frame's on line goes first, its push done before the start line, so the frame
        # command reads its own line; only the process that keeps the start lights it
        first = (lambda: frame_on(env, pane, event, now)) if (
            event.get("tool_name") == ASK_TOOL) else None
        return start(env, "claude", pane, event, now, first)
    if name == ASK_EVENT:
        frame_on(env, pane, event, now)
        return "frame on"
    if name in END_EVENTS:
        return end(env, "claude", pane, event, now)
    did = []
    if name in CLAUDE_OFF_EVENTS and not event.get("agent_id") and calls_off(env, pane, now):
        did.append("calls off")
    if name in ANSWER_EVENTS or (name == IDLE_EVENT
                                 and event.get("notification_type") == IDLE_TYPE):
        if frame_off(env, pane, event, now, any_event=True):
            did.append("frame off")
    elif name == BATCH_EVENT:
        calls = event.get("tool_calls")
        if frame_off(env, pane, event, now, any_event=False,
                     calls=calls if isinstance(calls, list) else []):
            did.append("frame off")
    if "calls off" in did:
        off_tick(env)  # after the frame's off, so a tick that hangs never holds the frame on
    return " and ".join(did) or "nothing"


# ---------------------------------------------------------------- the process


def _at_deadline() -> None:
    if _append is not None:
        _append.end_all()
    _writing.acquire(timeout=WRITE_GRACE_S)  # a write under way finishes first
    os._exit(0)


def main(argv: list) -> int:
    sys.dont_write_bytecode = True  # nothing is written into the plugin's folder at run time
    env = os.environ
    if pane_of(env) is None:
        return 0  # outside a Tern pane: nothing at all, not even a read of the input
    global _deadline
    _deadline = time.monotonic() + DEADLINE_S
    watch = threading.Timer(DEADLINE_S, _at_deadline)
    watch.daemon = True
    watch.start()
    try:
        append_module()  # first, so a missing neighbor is the first thing the log names
        try:
            event = json.loads(sys.stdin.buffer.read().decode("utf-8", errors="replace") or "{}")
        except ValueError:
            log(env, "the event on standard input is not JSON")
            return 0
        handle(event, env, codex="--codex" in argv)
    except Exception as exc:  # noqa: BLE001 - the plugin never fails a tool call
        log(env, f"ring_helper failed: {type(exc).__name__}: {exc}")
    finally:
        watch.cancel()
        if _append is not None:
            _append.end_all()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
