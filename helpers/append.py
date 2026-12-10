"""One line appended to the rings' calls file, and the small helpers the rings tab and the ring
helper share.

usage: append.py CALLS [--fill-tab] [LINE]
  LINE is one JSON object; without it the line is read from standard input (the road the
  plugin's host half uses, so no JSON is quoted on a Windows command line).
  --fill-tab: a line with no tab name gets its pane's tab name, and its title when it has none,
  from `tern ls --json` (`sessions[s].tabs[t].name` and `.blocks[b].title`, matched on the block
  id). Without Tern on this machine, or with no listing inside LS_TIMEOUT_S, the line goes in as
  it came. The listing runs through run_cut, so a listing cut at its time limit leaves nothing
  running.
Exit 0: written, or nothing written because the plugin is not set up. Exit 2: the line is not
one JSON object with a time, a pane and a kind (a tick line's "count", when there, a whole number
1 to 99); nothing written.

Shared with rings.luau, which imports this file by putting the helpers folder on `sys.path`:
`tern_program()` and `run_cut(argv, cut_s)`. Shared with the other helpers, which load this file
by its own path: `set_up(data)` and `write_then_look(data, path)`, the rule every helper writes
by. The plugin is set up while `set-up.json` is in its data folder; only a person's choice on the
setup page writes it, and "Put everything back" removes it before anything else. A helper writes
into the data folder only while it is there, makes no folder, and after each write looks again:
if the file has gone, it removes what it just wrote. So a write racing the way back leaves
nothing behind.

One write at the file's end as one step: on Windows a handle opened with append rights only
(FILE_APPEND_DATA), elsewhere O_APPEND, so writers in many processes never land on the same
place. After the append, a file whose first line is older than an hour is cut to the last hour,
except each pane's newest frame line, kept whatever its age: the kept lines go to a new file
beside it, then any line appended since the read is carried over, then the new file replaces the
old (`os.replace`). A lock folder beside the file lets one trimmer at a time, and the appender
takes the same lock for its one write (a short wait), so no line lands between a trim's read and
its replace; the trim's temp file is deleted on any failure.

Python's own library only, Python 3.9 or later, the same file on Windows, a Mac and Linux.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

HOUR = 3600.0
# "calls-off": the line that a pane's turn ended, so a start of that pane with no end stops running
KINDS = ("claude", "codex", "shell", "codex-tokens", "frame", "calls-off")
PHASES = ("start", "end")  # a call's line; a line with no phase reads as an end
LS_TIMEOUT_S = 3.0
LOCK_STALE_S = 30.0
LOCK_STEP_S = 0.01
APPEND_WAIT_S = 2.0
REPLACE_TRIES = 20
# The born record: {pane: {"born": <unix seconds>, "daemon": <the Tern that owns the pane, as
# tern_id gives it, or None when none is found>}} beside the calls file.
BORN = "born.json"
BORN_LOCK_WAIT_S = 0.3
# Windows: Tern's own program, also as an update renames the running one
TERN_NAMES = ("tern.exe", ".tern.exe.old-")
CHAIN_MAX = 32  # parents read up this process's chain to find its Tern
# A Mac: Tern's program inside its app, for all users and for one
MAC_TERN = ("/Applications/Tern.app/Contents/MacOS/tern",
            "~/Applications/Tern.app/Contents/MacOS/tern")
# The processes run_cut started that still run, so a caller that must end at once (the ring
# helper at its deadline) can end them whole: {pid: (child, Windows job or None)}
LIVE: dict = {}
SET_UP = "set-up.json"  # in the data folder while the plugin is set up


def set_up(data: str | Path) -> bool:
    """True while the plugin is set up: `set-up.json` is in the data folder `data`."""
    return (Path(data) / SET_UP).is_file()


def write_then_look(data: str | Path, path: str | Path) -> bool:
    """The look after a write of `path` into the data folder `data`: True while the plugin is
    still set up; else the write is removed and False."""
    if set_up(data):
        return True
    try:
        Path(path).unlink()
    except OSError:
        pass
    return False


def one_line(text: str) -> dict:
    obj = json.loads(text)
    if not isinstance(obj, dict):
        raise ValueError("not one JSON object")
    if not isinstance(obj.get("t"), (int, float)) or isinstance(obj.get("t"), bool):
        raise ValueError("no time")
    if obj.get("pane") in (None, ""):
        raise ValueError("no pane")
    if obj.get("kind") not in KINDS:
        raise ValueError(f"kind is not one of {', '.join(KINDS)}")
    if "phase" in obj and obj["phase"] not in PHASES:
        raise ValueError(f"phase is not one of {', '.join(PHASES)}")
    count = obj.get("count")
    if count is not None and (not isinstance(count, int) or isinstance(count, bool)
                              or not 1 <= count <= 99):
        raise ValueError("count is not a whole number 1 to 99")
    return obj


def encode(obj: dict) -> bytes:
    return (json.dumps(obj, separators=(",", ":"), ensure_ascii=True) + "\n").encode("ascii")


def torn(path: str | Path) -> bool:
    """True when the file's last line has no newline. Every writer writes whole lines in one step,
    so such a line is torn (a writer that died), never one still being written."""
    try:
        with open(path, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            if fh.tell() == 0:
                return False
            fh.seek(-1, os.SEEK_END)
            return fh.read(1) != b"\n"
    except OSError:
        return False


def append(path: str | Path, data: bytes) -> None:
    path = str(path)
    if torn(path):
        data = b"\n" + data  # the torn line ends here, as one broken line; the new one stays whole
    if sys.platform == "win32":
        import ctypes
        import ctypes.wintypes as wt

        k = ctypes.WinDLL("kernel32", use_last_error=True)
        k.CreateFileW.restype = wt.HANDLE
        k.CreateFileW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p, wt.DWORD,
                                  wt.DWORD, wt.HANDLE]
        k.WriteFile.argtypes = [wt.HANDLE, ctypes.c_char_p, wt.DWORD,
                                ctypes.POINTER(wt.DWORD), ctypes.c_void_p]
        k.CloseHandle.argtypes = [wt.HANDLE]
        file_append_data, share_all, open_always, normal = 0x4, 0x7, 4, 0x80
        handle = k.CreateFileW(path, file_append_data, share_all, None, open_always, normal, None)
        if handle in (None, wt.HANDLE(-1).value):
            raise OSError(f"CreateFileW {path}: error {ctypes.get_last_error()}")
        try:
            done = wt.DWORD()
            if not k.WriteFile(handle, data, len(data), ctypes.byref(done), None) \
                    or done.value != len(data):
                raise OSError(f"WriteFile {path}: error {ctypes.get_last_error()}")
        finally:
            k.CloseHandle(handle)
        return
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        if os.write(fd, data) != len(data):
            raise OSError(f"short write to {path}")
    finally:
        os.close(fd)


# ---------------------------------------------------------------- the tab name


def tern_program() -> str | None:
    """Tern's command-line program on this machine, or None: `tern` on the PATH (`tern.com` on
    Windows), else the program a Tern pane names in TERN_EXE, else where Tern installs itself:
    `%LOCALAPPDATA%\\Programs\\Tern` on Windows, the app's own folder on a Mac. Linux has no
    install folder of its own, so there it is the PATH or TERN_EXE."""
    names = ("tern.com", "tern") if sys.platform == "win32" else ("tern",)
    for name in names:
        found = shutil.which(name)
        if found:
            return found
    exe = os.environ.get("TERN_EXE")
    if exe and os.path.isfile(exe):
        return exe
    if sys.platform == "win32":
        local = os.environ.get("LOCALAPPDATA")
        if local:
            path = Path(local) / "Programs" / "Tern" / "tern.com"
            if path.is_file():
                return str(path)
    elif sys.platform == "darwin":
        for place in MAC_TERN:
            path = Path(os.path.expanduser(place))
            if path.is_file():
                return str(path)
    return None


def _win_job():
    """Windows: (kernel32, ntdll, a job handle with kill-on-close), or None when no job is made."""
    import ctypes
    import ctypes.wintypes as wt

    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateJobObjectW.restype = wt.HANDLE
    k.CreateJobObjectW.argtypes = [ctypes.c_void_p, wt.LPCWSTR]
    k.SetInformationJobObject.argtypes = [wt.HANDLE, ctypes.c_int, ctypes.c_void_p, wt.DWORD]
    k.OpenProcess.restype = wt.HANDLE
    k.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
    k.AssignProcessToJobObject.argtypes = [wt.HANDLE, wt.HANDLE]
    k.TerminateJobObject.argtypes = [wt.HANDLE, wt.UINT]
    k.CloseHandle.argtypes = [wt.HANDLE]
    nt = ctypes.WinDLL("ntdll")
    nt.NtResumeProcess.argtypes = [wt.HANDLE]

    class Basic(ctypes.Structure):
        _fields_ = [("a", ctypes.c_int64), ("b", ctypes.c_int64), ("LimitFlags", wt.DWORD),
                    ("c", ctypes.c_size_t), ("d", ctypes.c_size_t), ("e", wt.DWORD),
                    ("f", ctypes.c_size_t), ("g", wt.DWORD), ("h", wt.DWORD)]

    class Extended(ctypes.Structure):
        _fields_ = [("basic", Basic), ("io", ctypes.c_uint64 * 6), ("i", ctypes.c_size_t),
                    ("j", ctypes.c_size_t), ("m", ctypes.c_size_t), ("n", ctypes.c_size_t)]

    handle = k.CreateJobObjectW(None, None)
    if not handle:
        return None
    info = Extended()
    info.basic.LimitFlags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if not k.SetInformationJobObject(handle, 9, ctypes.byref(info), ctypes.sizeof(info)):
        k.CloseHandle(handle)
        return None
    return k, nt, handle


def run_cut(argv: list[str], cut_s: float, env: dict | None = None) -> str | None:
    """Run `argv` for at most `cut_s` seconds, with `env` when given (else this process's own);
    its standard output when it ended in time with 0, else None. On Windows the call runs inside
    a kill-on-close job: started suspended, joined to the job, then resumed, so nothing it starts
    slips out; the job is killed at the cut and at every exit of this function, and closes (so
    kills) with this process if Tern ends it first. So a cut `tern ls` leaves no `tern.exe` or
    `conhost.exe` (tern.com starts both) and never waits on a pipe a grandchild still holds. On a
    Mac and Linux the call runs in its own process group, ended whole at the cut."""
    win = _win_job() if sys.platform == "win32" else None
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) | (0x4 if win else 0)  # CREATE_SUSPENDED
    try:
        child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, creationflags=flags,
                                 start_new_session=sys.platform != "win32",
                                 env=None if env is None else dict(env))
    except OSError:
        if win:
            win[0].CloseHandle(win[2])
        return None
    LIVE[child.pid] = (child, win)
    try:
        if win:
            k, nt, job = win
            proc = k.OpenProcess(0x0800 | 0x0100 | 0x0001 | 0x1000, False, child.pid)
            if not proc:
                child.kill()
                return None
            try:
                k.AssignProcessToJobObject(job, proc)
            finally:
                nt.NtResumeProcess(proc)  # resumed whatever happens, so none waits forever
                k.CloseHandle(proc)
        try:
            out, _ = child.communicate(timeout=cut_s)
        except subprocess.TimeoutExpired:
            _kill(child, win)
            try:
                child.communicate(timeout=1.0)
            except (subprocess.TimeoutExpired, OSError, ValueError):
                pass
            return None
        if child.returncode != 0:
            return None
        return out.decode("utf-8", errors="replace")
    except (OSError, ValueError):
        return None
    finally:
        LIVE.pop(child.pid, None)
        _kill(child, win)
        if win:
            win[0].CloseHandle(win[2])


def end_all() -> None:
    """Every call run_cut started that still runs, ended whole: for a caller that must stop at
    once."""
    for child, win in list(LIVE.values()):
        _kill(child, win)


def _kill(child: subprocess.Popen, win) -> None:
    """The job (Windows) or the process group (a Mac and Linux) killed whole, what the call
    started too, even once the call itself has ended; the child itself too."""
    if win:
        win[0].TerminateJobObject(win[2], 1)
    elif sys.platform != "win32":
        try:
            os.killpg(child.pid, 9)
        except OSError:
            pass
    if child.poll() is None:
        try:
            child.kill()
        except OSError:
            pass


def tab_of(listing: dict, pane: object) -> tuple[str | None, str | None]:
    """(tab name, block title) of block `pane` in a `tern ls --json` listing."""
    want = str(pane)
    for session in listing.get("sessions") or []:
        for tab in session.get("tabs") or []:
            for block in tab.get("blocks") or []:
                if str(block.get("id")) == want:
                    return tab.get("name") or None, block.get("title") or None
    return None, None


def fill_tab(obj: dict, program: str | None = None) -> dict:
    """The line with its tab name (and title, when it had none) from `tern ls --json`."""
    return fill_tab_listed(obj, program)[0]


def fill_tab_listed(obj: dict, program: str | None = None) -> tuple[dict, set[str] | None]:
    """`fill_tab`, and the ids of every block the listing holds (None when no listing ran or it
    gave no answer), for the born record's closed panes."""
    if obj.get("tab"):
        return obj, None
    program = program or tern_program()
    if not program:
        return obj, None
    out = run_cut([program, "ls", "--json"], LS_TIMEOUT_S)
    try:
        listing = json.loads(out) if out else None
    except ValueError:
        return obj, None
    if not isinstance(listing, dict):
        return obj, None
    tab, title = tab_of(listing, obj.get("pane"))
    if tab:
        obj["tab"] = tab
    if title and not obj.get("title"):
        obj["title"] = title
    return obj, panes_of(listing)


def panes_of(listing: dict) -> set[str]:
    """Every block id in a `tern ls --json` listing, as text."""
    return {str(block.get("id"))
            for session in listing.get("sessions") or [] if isinstance(session, dict)
            for tab in session.get("tabs") or [] if isinstance(tab, dict)
            for block in tab.get("blocks") or [] if isinstance(block, dict)}


# ---------------------------------------------------------------- the hour


def parse(line: bytes) -> dict | None:
    try:
        obj = json.loads(line)
    except ValueError:
        return None
    return obj if isinstance(obj, dict) else None


def line_time(line: bytes) -> float | None:
    obj = parse(line)
    t = obj.get("t") if obj else None
    return float(t) if isinstance(t, (int, float)) and not isinstance(t, bool) else None


def plan(whole: bytes, now: float) -> tuple[list[bytes], int]:
    """(the lines kept, how many dropped) of the file's complete lines. A line older than an hour
    is dropped, except each pane's newest frame line, kept whatever its age: a pane still waiting
    on the person keeps its frame however long it waits. An older frame line of the same pane
    goes with the hour. (`zip` here takes no `strict`: that needs Python 3.10, and both lists come
    from the same lines.)"""
    lines = whole.splitlines(keepends=True)
    objs = [parse(line) for line in lines]
    newest_frame: dict[str, int] = {}
    for i, obj in enumerate(objs):
        if obj and obj.get("kind") == "frame" and obj.get("pane") not in (None, ""):
            newest_frame[str(obj.get("pane"))] = i
    kept, dropped = [], 0
    for i, (line, obj) in enumerate(zip(lines, objs)):
        t = obj.get("t") if obj else None
        old = isinstance(t, (int, float)) and not isinstance(t, bool) and t < now - HOUR
        if old and not (obj.get("kind") == "frame"
                        and newest_frame.get(str(obj.get("pane"))) == i):
            dropped += 1
        elif line.strip():
            kept.append(line)
    return kept, dropped


def needs_trim(path: Path, now: float) -> bool:
    try:
        with open(path, "rb") as fh:
            first = fh.readline()
    except OSError:
        return False
    t = line_time(first) if first.endswith(b"\n") else None
    if t is None or t >= now - HOUR:
        return False
    # the first line is past the hour; it may be a pane's newest frame line, kept, so ask the plan
    try:
        data = path.read_bytes()
    except OSError:
        return False
    return plan(data[:data.rfind(b"\n") + 1], now)[1] > 0


def take_lock(lock: Path, wait_s: float) -> bool:
    """The lock folder, made by this process; a lock older than LOCK_STALE_S is a holder that
    died and is cleared. Tries for up to `wait_s` seconds."""
    deadline = time.monotonic() + wait_s
    while True:
        try:
            lock.mkdir()
            return True
        except FileExistsError:
            try:
                if time.time() - lock.stat().st_mtime >= LOCK_STALE_S:
                    lock.rmdir()
                    continue
            except OSError:
                pass
        except OSError:
            return False
        if time.monotonic() >= deadline:
            return False
        time.sleep(LOCK_STEP_S)


def drop_lock(lock: Path) -> None:
    try:
        lock.rmdir()
    except OSError:
        pass


def lock_of(path: Path) -> Path:
    return path.with_name(path.name + ".lock")


def append_locked(path: str | Path, data: bytes) -> bool:
    """The appender's one write, under the trim's lock folder, so no line lands between a trim's
    read and its replace. A lock not freed within APPEND_WAIT_S (a trim takes milliseconds) still
    gets the write, as before the lock, so a line is never dropped for the lock's sake. Only while
    the plugin is set up (the file's own folder is the data folder), with the look after the
    write; True when the line went in and stays."""
    path = Path(path)
    if not set_up(path.parent):
        return False
    lock = lock_of(path)
    held = take_lock(lock, APPEND_WAIT_S)
    try:
        append(path, data)
    finally:
        if held:
            drop_lock(lock)
    return write_then_look(path.parent, path)


def trim(path: str | Path, now: float | None = None) -> int:
    """Cut the file to the last hour, each pane's newest frame line kept whatever its age (see
    plan); return how many lines were dropped (0 when another trimmer holds the lock, or the
    replace failed). Appenders wait on the same lock, so no line lands while it works; a line
    written past the lock anyway is carried over, not lost. Its temp file never stays behind.
    Only while the plugin is set up, with the look after the replace."""
    path = Path(path)
    now = time.time() if now is None else now
    if not set_up(path.parent):
        return 0
    lock = lock_of(path)
    if not take_lock(lock, 0):
        return 0
    tmp = path.with_name(path.name + f".trim-{os.getpid()}")
    try:
        data = path.read_bytes()
        whole = data[:data.rfind(b"\n") + 1]
        kept, dropped = plan(whole, now)
        if not dropped:
            return 0
        tmp.write_bytes(b"".join(kept))
        # a line that came in since the read goes over too
        later = path.read_bytes()[len(whole):]
        if later:
            with open(tmp, "ab") as fh:
                fh.write(later)
        for attempt in range(REPLACE_TRIES):
            try:
                os.replace(tmp, path)
                return dropped if write_then_look(path.parent, path) else 0
            except PermissionError:
                # Windows: a reader holds the file open; try again shortly
                if attempt == REPLACE_TRIES - 1:
                    return 0
                time.sleep(LOCK_STEP_S)
        return 0
    except OSError:
        return 0
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass
        drop_lock(lock)


# ---------------------------------------------------------------- the Tern that owns a pane


def tern_id(env=None) -> str | None:
    """The Tern that owns this process's pane, as a word that changes when that Tern starts
    again, or None when it cannot be told.

    Windows: "<id>:<creation time>" of the first Tern process up this process's own parent chain
    (`tern_up_chain`), in the folder of the pane's TERN_EXE.
    A Mac and Linux: "sock:<inode>:<change time>:<path>" of the daemon's socket file, which a pane
    names in TERN_PANE_SOCKET: Tern makes that file anew each time its daemon starts, so a
    restarted Tern gives a new word. One stat, no process list."""
    env = os.environ if env is None else env
    if sys.platform == "win32":
        exe = env.get("TERN_EXE")
        return tern_up_chain(str(Path(exe).parent) if exe else None)
    path = env.get("TERN_PANE_SOCKET")
    if not path:
        return None
    try:
        st = os.stat(path)
    except OSError:
        return None
    return f"sock:{st.st_ino}:{st.st_ctime_ns}:{path}"


def _socket_alive(daemon: str) -> bool:
    """A Mac and Linux: False only when the socket file a "sock:" word names is gone or was made
    anew (another inode or change time); True when it is the same file."""
    _sock, ino, ctime, path = (daemon.split(":", 3) + ["", "", "", ""])[:4]
    if not (ino.isdigit() and ctime.isdigit() and path):
        return True
    try:
        st = os.stat(path)
    except FileNotFoundError:
        return False
    except OSError:
        return True
    return st.st_ino == int(ino) and st.st_ctime_ns == int(ctime)


# ---------------------------------------------------------------- the born record


def _kernel():
    import ctypes
    import ctypes.wintypes as wt

    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.OpenProcess.restype = wt.HANDLE
    k.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
    k.QueryFullProcessImageNameW.argtypes = [wt.HANDLE, wt.DWORD, wt.LPWSTR,
                                             ctypes.POINTER(wt.DWORD)]
    k.GetProcessTimes.argtypes = [wt.HANDLE] + [ctypes.c_void_p] * 4
    k.GetExitCodeProcess.argtypes = [wt.HANDLE, ctypes.POINTER(wt.DWORD)]
    k.CloseHandle.argtypes = [wt.HANDLE]
    return ctypes, wt, k


def _created(ctypes, wt, k, handle) -> int | None:
    ft = [wt.FILETIME() for _ in range(4)]
    if not k.GetProcessTimes(handle, *[ctypes.byref(f) for f in ft]):
        return None
    return ft[0].dwHighDateTime << 32 | ft[0].dwLowDateTime


def tern_up_chain(home: str | None = None, names: tuple[str, str] = TERN_NAMES) -> str | None:
    """The Tern process this process runs under, as "<id>:<creation time>": the first process up
    its own parent chain whose program is Tern's (`names[0]`, or a name starting `names[1]`, as an
    update renames the running one), in the folder `home` when given. Each step opens one process
    by its id and reads its parent (NtQueryInformationProcess), never a process list; a parent born
    after its child is a reused id, and the walk stops. None off Windows (`tern_id` gives a Mac
    and Linux their own word) or with no such process."""
    if sys.platform != "win32":
        return None
    want = os.path.normcase(home) if home else None
    try:
        ctypes, wt, k = _kernel()
        nt = ctypes.WinDLL("ntdll")
        nt.NtQueryInformationProcess.argtypes = [wt.HANDLE, ctypes.c_int, ctypes.c_void_p,
                                                 wt.ULONG, ctypes.c_void_p]
        pid, child_born = os.getpid(), None
        for _ in range(CHAIN_MAX):
            h = k.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
            if not h:
                return None
            try:
                buf = ctypes.create_unicode_buffer(1024)
                n = wt.DWORD(1024)
                image = buf.value if k.QueryFullProcessImageNameW(h, 0, buf,
                                                                  ctypes.byref(n)) else ""
                born = _created(ctypes, wt, k, h)
                if born is None:
                    return None
                pbi = (ctypes.c_size_t * 6)()
                if nt.NtQueryInformationProcess(h, 0, ctypes.byref(pbi), ctypes.sizeof(pbi),
                                                None) != 0:
                    return None
            finally:
                k.CloseHandle(h)
            if child_born is not None and born > child_born:
                return None  # this id was given out again after the child started
            name = os.path.basename(image).lower()
            if (pid != os.getpid()
                    and (want is None or os.path.normcase(os.path.dirname(image)) == want)
                    and (name == names[0] or name.startswith(names[1]))):
                return f"{pid}:{born}"
            pid, child_born = int(pbi[5]), born
            if not pid:
                return None
    except (OSError, AttributeError, ValueError):
        return None
    return None


def tern_alive(daemon: object) -> bool:
    """False only when the process a born entry names is known gone: no process has that id, or
    the one that has it was created at another time (the id given out again), or it has ended.
    On a Mac and Linux, a "sock:" word: its socket file is gone or was made anew. True when it
    runs, and when it cannot be told (no daemon kept, a word of another system, a read refused),
    so an entry is never dropped on a guess."""
    if not isinstance(daemon, str):
        return True
    if daemon.startswith("sock:"):
        return True if sys.platform == "win32" else _socket_alive(daemon)
    if sys.platform != "win32":
        return True
    pid, _, born = daemon.partition(":")
    if not (pid.isdigit() and born.isdigit()):
        return True
    try:
        ctypes, wt, k = _kernel()
        h = k.OpenProcess(0x1000, False, int(pid))
        if not h:
            return ctypes.get_last_error() != 87  # ERROR_INVALID_PARAMETER: no such process
        try:
            code = wt.DWORD()
            if k.GetExitCodeProcess(h, ctypes.byref(code)) and code.value != 259:
                return False  # STILL_ACTIVE is 259
            return _created(ctypes, wt, k, h) in (None, int(born))
        finally:
            k.CloseHandle(h)
    except (OSError, AttributeError, ValueError):
        return True


def read_born(path: Path) -> dict:
    """The born record, each entry checked; a missing or broken file reads as empty."""
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(doc, dict):
        return {}
    return {str(k): v for k, v in doc.items()
            if isinstance(v, dict) and isinstance(v.get("born"), (int, float))
            and not isinstance(v.get("born"), bool)}


def born_note(folder: str | Path, pane: object, daemon: str | None, now: float,
              panes: set[str] | None = None, wait_s: float = BORN_LOCK_WAIT_S) -> bool:
    """The born record after a line for `pane` went in (None: none, only the drop): the pane's
    entry added when it has none, `{"born": now, "daemon": daemon}`, and never changed after;
    every entry whose Tern process is gone (`tern_alive`) dropped, and, given `panes` (the block
    ids of a listing just read), every entry whose pane is not among them, never the writer's own.
    Read, make, `os.replace`, under its own lock folder (waiting at most `wait_s`): nothing is
    written when nothing changes, nor while the plugin is not set up, and the look follows the
    replace. True when the record was written and stays."""
    path = Path(folder) / BORN
    if not set_up(folder):
        return False
    key = None if pane in (None, "") else str(pane)

    def changed(doc: dict) -> dict | None:
        status = {d: tern_alive(d) for d in {v.get("daemon") for v in doc.values()}}
        keep = {k: v for k, v in doc.items()
                if k == key or (status[v.get("daemon")]
                                and (panes is None or k in panes))}
        if key is not None and key not in keep:
            keep[key] = {"born": now, "daemon": daemon}
        elif key is not None and not status[keep[key].get("daemon")]:
            keep[key] = {"born": now, "daemon": daemon}  # a pane of a Tern that is gone
        return None if keep == doc else keep

    if changed(read_born(path)) is None:
        return False
    lock = lock_of(path)
    if not take_lock(lock, wait_s):
        return False
    tmp = path.with_name(f"{path.name}.{os.getpid()}")
    try:
        doc = changed(read_born(path))
        if doc is None:
            return False
        tmp.write_text(json.dumps(doc, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, path)
        return write_then_look(folder, path)
    except OSError:
        return False
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass
        drop_lock(lock)


def main(argv: list[str]) -> int:
    args = [a for a in argv if a != "--fill-tab"]
    if not args:
        print(__doc__)
        return 2
    text = args[1] if len(args) > 1 else sys.stdin.read()
    try:
        obj = one_line(text)
    except ValueError as exc:
        print(f"refused: {exc}", file=sys.stderr)
        return 2
    path = Path(args[0])
    if not set_up(path.parent):
        return 0  # nothing is set up: nothing written, and no listing asked for
    panes = None
    if "--fill-tab" in argv:
        obj, panes = fill_tab_listed(obj)
    append_locked(path, encode(obj))
    now = time.time()
    if needs_trim(path, now):
        trim(path, now)
    # the plugin's own line (a shell pane's): its pane's born entry, with the Tern that owns it
    # found as the ring helper finds it
    born_note(path.parent, obj.get("pane"), tern_id(), obj["t"], panes)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
