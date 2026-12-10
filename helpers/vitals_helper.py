"""AI Event Rings: the vitals reader.

Usage:
    <python> -I -B vitals_helper.py <data folder>     the picked rows as JSON on standard input

Standard input is { "rows": [ { "name", "kind", "path" } ] }, the rows the person picked. Only
three kinds are read here; a row of the fourth kind ("reading") is written by another program:

    disk   a disk by its path: its free space and its size
    share  a network share by its path: the same
    gpu    the graphics card, through nvidia-smi on PATH: its load, its memory and the load of
           the last 10 minutes

Each reading goes into <data folder>/readings.json under the row's name:

    { "value": <number>, "unit": <words>, "read": <epoch s>, "total": <number>,
      "series": [[<epoch s>, <percent>], ...], "mem_used": <MiB>, "mem_total": <MiB> }

through a temporary file and a rename; every other entry in the file stays as it was. A reading
that fails keeps its last number and the time it was read, and the reason goes into
<data folder>/vitals-state.json ({ "rows": { <name>: { "why": "missing" | "no_answer" | "none",
"at": <epoch s> } } }), which the vitals box reads: "missing" is a path not on this machine,
"no_answer" a path or a program that did not answer in time, "none" no nvidia-smi on PATH.
Each row is cut at its own time limit and the whole run at one limit. A failure writes one plain
line to vitals-helper-log.txt in the data folder, and the program exits 0.
Every file here is written only while the plugin is set up (set-up.json in the data folder), with
the look after each write, through the shared pair in append.py beside this file; no folder is
made.
Python's own library only, Python 3.9 or later, the same file on Windows, a Mac and Linux.
"""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

ROW_S = 5.0  # one row's limit
WHOLE_S = 12.0  # the whole run's limit
SERIES_S = 600  # the graphics card's graph: the last 10 minutes
READINGS = "readings.json"
STATE = "vitals-state.json"
LOG = "vitals-helper-log.txt"
MAX_BYTES = 1048576
REPLACE_TRIES = 20  # a rename refused while a reader holds the file: tries, then give up
REPLACE_STEP_S = 0.01

WINDOWS = sys.platform.startswith("win")
HERE = Path(__file__).resolve().parent
_shared = None


def shared():
    """append.py beside this file, loaded once by its own path (never by sys.path), no bytecode
    written: its set_up and write_then_look are the rule every write here follows."""
    global _shared
    if _shared is None:
        path = HERE / "append.py"
        if not path.is_file():
            raise FileNotFoundError("append.py is missing beside vitals_helper.py in %s" % HERE)
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("ai_event_rings_append", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _shared = module
    return _shared


def data_folder() -> Path:
    """The plugin's data folder by the system's rule, for a program that is not handed one."""
    named = os.environ.get("TERN_CONFIG_DIR")
    if named:
        state = Path(named)
    elif WINDOWS:
        state = Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local") / "Tern"
    elif sys.platform == "darwin":
        state = Path.home() / "Library" / "Application Support" / "Tern"
    else:
        xdg = os.environ.get("XDG_STATE_HOME")
        state = (Path(xdg) if xdg else Path.home() / ".local" / "state") / "tern"
    return state / "plugin-data" / "ai-event-rings"


def read_json(path: Path) -> dict:
    try:
        if path.stat().st_size > MAX_BYTES:
            return {}
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def write_json(path: Path, data: dict) -> None:
    """The whole file through a temporary file and a rename, so a reader never sees half. On
    Windows a rename is refused while another program holds the file open, so it is tried again,
    REPLACE_TRIES times, REPLACE_STEP_S apart; when the last try fails, the temporary file is
    removed and the error goes to the caller. Only while the plugin is set up (the file's own
    folder is the data folder), with the look after the write."""
    ap = shared()
    if not ap.set_up(path.parent):
        return
    tmp = path.with_name("%s.%d.tmp" % (path.name, os.getpid()))
    try:
        tmp.write_text(json.dumps(data, indent=1) + "\n", encoding="utf-8")
        for attempt in range(REPLACE_TRIES):
            try:
                os.replace(str(tmp), str(path))
                ap.write_then_look(path.parent, path)
                return
            except PermissionError:
                if attempt == REPLACE_TRIES - 1:
                    raise
                time.sleep(REPLACE_STEP_S)
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass


def write_entries(data: Path, entries: dict) -> None:
    """These entries into readings.json; every other entry stays as it was. The file is read
    again just before the write, so another writer's entry is kept."""
    if not entries:
        return
    path = data / READINGS
    now = read_json(path)
    now.update(entries)
    write_json(path, now)


def log(data: Path, text: str) -> None:
    """One plain line into the log, only while the plugin is set up, with the look after the
    write; nothing raised."""
    try:
        ap = shared()
        if not ap.set_up(data):
            return
        with open(data / LOG, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%dT%H:%M:%SZ ", time.gmtime()) + text + "\n")
        ap.write_then_look(data, data / LOG)
    except (OSError, ImportError):
        pass


def cut_run(fn, limit: float):
    """(finished, value or the exception) of fn() run in its own thread, given up at limit s."""
    box = {}

    def go():
        try:
            box["value"] = fn()
        except BaseException as exc:  # noqa: BLE001 - handed back to the caller
            box["error"] = exc

    t = threading.Thread(target=go, daemon=True)
    t.start()
    t.join(limit)
    if t.is_alive():
        return False, None
    return True, box.get("error", box.get("value"))


# ---------------------------------------------------------------- the readings


def read_space(path: str, now: float, share: bool):
    """(entry, None) for a disk's or a share's free space, else (None, why). A share that cannot
    be reached did not answer (Windows names an unreachable network path "not found")."""
    done, got = cut_run(lambda: shutil.disk_usage(path), ROW_S)
    if not done:
        return None, "no_answer"
    if isinstance(got, FileNotFoundError) and not share:
        return None, "missing"
    if isinstance(got, BaseException):
        return None, "no_answer"
    return {"value": int(got.free), "unit": "B", "total": int(got.total), "read": round(now)}, None


def read_gpu(before, now: float):
    """(entry, None) for the graphics card, keeping the last 10 minutes of load, else (None, why)."""
    found = shutil.which("nvidia-smi")  # PATH only, as a person's shell finds it
    if not found:
        return None, "none"
    argv = [found, "--query-gpu=utilization.gpu,memory.used,memory.total",
            "--format=csv,noheader,nounits"]
    kw = {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0)} if WINDOWS else {}
    try:
        res = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True,
                             timeout=ROW_S, **kw)
    except subprocess.TimeoutExpired:
        return None, "no_answer"
    except OSError:
        return None, "none"
    line = res.stdout.decode("utf-8", "replace").strip().splitlines()
    try:
        load, used, total = (float(x) for x in line[0].split(","))
    except (IndexError, ValueError):
        return None, "no_answer"
    series = before.get("series") if isinstance(before, dict) else None
    kept = [p for p in (series if isinstance(series, list) else [])
            if isinstance(p, list) and len(p) == 2 and isinstance(p[0], (int, float))
            and now - SERIES_S <= p[0] <= now]
    kept.append([round(now), round(load, 1)])
    return {"value": round(load, 1), "unit": "%", "mem_used": round(used),
            "mem_total": round(total), "series": kept, "read": round(now)}, None


def read_rows(rows: list, old: dict) -> tuple:
    """(new entries, reasons) for the rows of the three kinds read here."""
    entries, whys = {}, {}
    lock = threading.Lock()

    def one(row):
        now = time.time()
        name, kind, path = row.get("name"), row.get("kind"), row.get("path")
        if kind in ("disk", "share") and isinstance(path, str) and path:
            entry, why = read_space(path, now, kind == "share")
        elif kind == "gpu":
            entry, why = read_gpu(old.get(name), now)
        else:
            return
        with lock:
            if entry is not None:
                entries[name] = entry
            else:
                whys[name] = {"why": why, "at": round(now)}

    picked = [r for r in rows if isinstance(r, dict) and isinstance(r.get("name"), str)
              and r.get("kind") in ("disk", "share", "gpu")]
    threads = [threading.Thread(target=one, args=(r,), daemon=True) for r in picked]
    for t in threads:
        t.start()
    deadline = time.monotonic() + WHOLE_S
    for t in threads:
        t.join(max(0.0, deadline - time.monotonic()))
    with lock:
        for r in picked:
            if r["name"] not in entries and r["name"] not in whys:
                whys[r["name"]] = {"why": "no_answer", "at": round(time.time())}
        return dict(entries), dict(whys)


def main(argv: list) -> int:
    if len(argv) != 1 or not argv[0]:
        print("usage: vitals_helper.py <data folder> < rows.json", file=sys.stderr)
        return 0
    data = Path(argv[0])
    try:
        asked = json.loads(sys.stdin.read() or "{}")
    except ValueError:
        log(data, "the rows on standard input are not JSON; nothing read")
        return 0
    rows = asked.get("rows") if isinstance(asked, dict) else None
    if not isinstance(rows, list):
        log(data, "no rows on standard input; nothing read")
        return 0
    try:
        old = read_json(data / READINGS)
        entries, whys = read_rows(rows, old)
        write_entries(data, entries)
        names = {r.get("name") for r in rows if isinstance(r, dict)}
        state = read_json(data / STATE).get("rows")
        state = {k: v for k, v in (state if isinstance(state, dict) else {}).items()
                 if k in names and k not in entries}
        state.update(whys)
        write_json(data / STATE, {"rows": state})
        for name, why in whys.items():
            log(data, "%s: %s" % (name, why["why"]))
    except Exception as exc:  # noqa: BLE001 - one plain line, and no failure for the caller
        log(data, "the vitals reader failed: %s" % exc)
    return 0


if __name__ == "__main__":
    code = main(sys.argv[1:])
    sys.stdout.flush()
    os._exit(code)  # a row still stuck on a share that does not answer never holds the exit
