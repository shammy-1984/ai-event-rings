"""AI Event Rings: what is on this machine, for the setup page.

Usage:
    <python> -I -B doctor.py <data folder>

Prints the report as one JSON line, its last line of output, on every run, and writes the same
object as <data folder>/doctor.json (through a temporary file and a rename) only while the plugin
is set up (set-up.json in the data folder), with the look after the write, through the shared
pair in append.py beside this file; no folder is made:

    python       this Python's version, "3.12" (under 3.9 nothing is written, exit 3)
    python_path  this Python's full path (sys.executable): the Python the live lines run
    claude       Claude Code is here (its command on PATH, or its settings folder)
    codex        Codex is here (its command on PATH, or its home folder)
    nvidia       nvidia-smi is on PATH and names a graphics card
    font         JetBrains Mono is installed
    status_line  the person's Claude Code settings name a status line of their own (this
                 plugin's own helpers/status_line.py counts as none)
    tern         Tern's version, "0.9.40", or null when no Tern answered
    shell_env    how the login shell's two values were read: "read" (the shell answered),
                 "failed" (no shell, or it gave no answer in time), "not_asked" (Windows, where
                 programs start from the registry's environment and no shell is asked)
    claude_config_dir, codex_home
                 CLAUDE_CONFIG_DIR and CODEX_HOME as the login shell gives them, or null (not
                 set there, or the shell not read); a value here names the folder the checks
                 above look in, ahead of this program's own environment
    claude_by, codex_by
                 how each agent was found: "folder" (its folder is there), "command" (only its
                 command on PATH), or null (not found)

Each check is cut at its own time limit and the whole run at one limit; a check that does not
answer in time counts as false. The Claude Code settings file is only read, never written.
Python's own library only, Python 3.9 or later, the same file on Windows, a Mac and Linux.
Exit 0 when doctor.json was written or nothing is set up (nothing written then), 1 when it could
not be written, 2 on a wrong call, 3 on a Python older than 3.9 (so the plugin tries its next
Python).
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

CHECK_S = 6.0  # one check's limit
WHOLE_S = 10.0  # the whole run's limit
SETTINGS_MAX = 4 * 1024 * 1024
FONT_NAME = "jetbrainsmono"

WINDOWS = sys.platform.startswith("win")
MAC = sys.platform == "darwin"


def run_cut(argv: list, cut_s: float = CHECK_S) -> tuple:
    """(exit code or None, standard output) of argv, ended at cut_s seconds."""
    kw = {}
    if WINDOWS:
        kw["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    else:
        kw["start_new_session"] = True
    try:
        proc = subprocess.Popen([str(a) for a in argv], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, **kw)
    except OSError:
        return None, ""
    try:
        out, _ = proc.communicate(timeout=cut_s)
    except subprocess.TimeoutExpired:
        if not WINDOWS:
            try:
                os.killpg(proc.pid, 9)
            except OSError:
                pass
        proc.kill()
        try:
            proc.communicate(timeout=1)
        except (subprocess.TimeoutExpired, OSError):
            pass
        return None, ""
    return proc.returncode, out.decode("utf-8", "replace")


def home() -> Path:
    return Path(os.path.expanduser("~"))


# ---------------------------------------------------------------- the login shell's two values
# A Tern started from the Dock or a desktop launcher does not see CLAUDE_CONFIG_DIR or CODEX_HOME
# when they are set only in a shell start-up file, and neither does this program, which Tern
# starts. Tern's own manual says that on a Mac and Linux it learns the environment for the
# programs it starts by running the person's login shell in the background; this does the same
# for the two values only: `$SHELL -l -i -c` prints each value between markers, the shell is cut
# at SHELL_S seconds in a process group of its own and ended whole, and everything else it prints
# (a greeting, a start-up file's noise) is ignored. On Windows there is no such capture: programs
# start from the user's environment as the registry has it, which os.environ already holds.

SHELL_S = 4.0
SHELL_VARS = ("CLAUDE_CONFIG_DIR", "CODEX_HOME")


def login_shell():
    """The person's login shell: $SHELL, else the account's own shell, else None."""
    named = os.environ.get("SHELL")
    if named:
        return named
    try:
        import pwd  # a Mac and Linux only
        return pwd.getpwuid(os.getuid()).pw_shell or None
    except (ImportError, KeyError, OSError):
        return None


def shell_values(shell=None, cut_s: float = SHELL_S) -> tuple:
    """("read", {name: value or None}) when the login shell answered, else ("failed", {}).
    The command works the same in sh, bash, zsh and fish: `printf` and `printenv` only."""
    shell = shell or login_shell()
    if not shell:
        return "failed", {}
    mark = "AER%sX" % os.urandom(8).hex()
    parts = ["printf %s0" % mark]
    for i, name in enumerate(SHELL_VARS, 1):
        parts += ["printenv %s" % name, "printf %s%d" % (mark, i)]
    code, out = run_cut([shell, "-l", "-i", "-c", "; ".join(parts)], cut_s)
    if code is None:
        return "failed", {}
    # mark0 <first value> mark1 <second value> mark2, anywhere in what the shell printed
    m = re.escape(mark)
    found = re.search(m + "0(.*?)" + m + "1(.*?)" + m + "2", out, re.S)
    if not found:
        return "failed", {}
    values = {}
    for name, text in zip(SHELL_VARS, found.groups()):
        if text.endswith("\n"):
            text = text[:-1]
        if text.endswith("\r"):
            text = text[:-1]
        values[name] = text or None
    return "read", values


SHELL = {"state": "not_asked", "values": {}}


def named_dir(name: str):
    """The folder a variable names: the login shell's value once it answered, else this
    program's own environment."""
    value = SHELL["values"].get(name) if SHELL["state"] == "read" else None
    return value or os.environ.get(name) or None


def claude_dir() -> Path:
    named = named_dir("CLAUDE_CONFIG_DIR")
    return Path(named) if named else home() / ".claude"


def codex_dir() -> Path:
    named = named_dir("CODEX_HOME")
    return Path(named) if named else home() / ".codex"


# ---------------------------------------------------------------- the checks


def found_by(command: str, folder: Path):
    """How an agent was found: "folder" (its folder is there), "command" (only its command on
    PATH), or None (not found)."""
    if folder.is_dir():
        return "folder"
    if shutil.which(command) is not None:
        return "command"
    return None


def has_claude() -> bool:
    return found_by("claude", claude_dir()) is not None


def has_codex() -> bool:
    return found_by("codex", codex_dir()) is not None


def has_nvidia() -> bool:
    found = shutil.which("nvidia-smi")  # PATH only, as a person's shell finds it
    if not found:
        return False
    code, out = run_cut([found, "-L"])
    return code == 0 and "GPU" in out


def is_ours(command: str) -> bool:
    """True when a status line command runs this plugin's own status_line.py."""
    flat = command.replace("\\", "/").lower()
    return "ai-event-rings/helpers/status_line.py" in flat


def own_status_line() -> bool:
    """True when the Claude Code settings name a status line of the person's own (read only);
    this plugin's own status line counts as none."""
    path = claude_dir() / "settings.json"
    try:
        if path.stat().st_size > SETTINGS_MAX:
            return False
        data = json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError):
        return False
    line = data.get("statusLine") if isinstance(data, dict) else None
    if not isinstance(line, dict):
        return False
    command = line.get("command")
    if isinstance(command, str) and command.strip():
        return not is_ours(command)
    return bool(line.get("type"))


def font_folders() -> list:
    if WINDOWS:
        windir = os.environ.get("WINDIR") or os.environ.get("SystemRoot") or "C:/Windows"
        local = os.environ.get("LOCALAPPDATA")
        out = [Path(windir) / "Fonts"]
        if local:
            out.append(Path(local) / "Microsoft" / "Windows" / "Fonts")
        return out
    if MAC:
        return [home() / "Library" / "Fonts", Path("/Library/Fonts"),
                Path("/System/Library/Fonts"), Path("/Network/Library/Fonts")]
    data_home = os.environ.get("XDG_DATA_HOME")
    return [Path(data_home) / "fonts" if data_home else home() / ".local" / "share" / "fonts",
            home() / ".fonts", Path("/usr/share/fonts"), Path("/usr/local/share/fonts")]


def plain_name(name: str) -> str:
    return re.sub(r"[^a-z0-9]", "", name.lower())


def has_font() -> bool:
    if not WINDOWS and not MAC and shutil.which("fc-list"):
        code, out = run_cut(["fc-list", ":", "family"])
        if code == 0:
            return any(FONT_NAME in plain_name(line) for line in out.splitlines())
    deadline = time.monotonic() + CHECK_S
    for folder in font_folders():
        try:
            for _root, _dirs, files in os.walk(folder):
                if any(FONT_NAME in plain_name(f) for f in files):
                    return True
                if time.monotonic() > deadline:
                    return False
        except OSError:
            continue
    return False


def tern_programs() -> list:
    out = []
    found = shutil.which("tern")
    if found:
        out.append(found)
    if WINDOWS:
        local = os.environ.get("LOCALAPPDATA")
        if local:
            out.append(str(Path(local) / "Programs" / "Tern" / "tern.com"))
    elif MAC:
        out += ["/Applications/Tern.app/Contents/MacOS/tern",
                str(home() / "Applications" / "Tern.app" / "Contents" / "MacOS" / "tern")]
    else:
        out.append(str(home() / ".local" / "bin" / "tern"))
    return [p for i, p in enumerate(out) if p not in out[:i] and Path(p).is_file()]


def tern_version():
    for program in tern_programs():
        code, out = run_cut([program, "--version"])
        found = re.search(r"\d+\.\d+\.\d+", out or "")
        if code == 0 and found:
            return found.group(0)
    return None


CHECKS = {
    "claude": has_claude,
    "codex": has_codex,
    "nvidia": has_nvidia,
    "font": has_font,
    "status_line": own_status_line,
    "tern": tern_version,
}


def run_checks(whole_s: float = WHOLE_S) -> dict:
    """Every check side by side, each answer or its fallback (false; null for tern) once the
    whole run's limit is reached."""
    found = {}

    def one(name, fn):
        try:
            found[name] = fn()
        except Exception:  # a check that breaks counts as not found
            found[name] = None

    threads = [threading.Thread(target=one, args=(n, fn), daemon=True) for n, fn in CHECKS.items()]
    for t in threads:
        t.start()
    deadline = time.monotonic() + whole_s
    for t in threads:
        t.join(max(0.0, deadline - time.monotonic()))
    out = {}
    for name in CHECKS:
        value = found.get(name)
        if name == "tern":
            out[name] = value if isinstance(value, str) else None
        else:
            out[name] = value is True
    return out


def shared():
    """append.py beside this file, loaded by its own path (never by sys.path), no bytecode
    written: its set_up and write_then_look are the rule the report's write follows."""
    path = Path(__file__).resolve().parent / "append.py"
    if not path.is_file():
        raise FileNotFoundError("append.py is missing beside doctor.py in %s" % path.parent)
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("ai_event_rings_append", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def write_report(data: Path, report: dict) -> bool:
    """doctor.json, only while the plugin is set up, with the look after the write; True when it
    was written and stays."""
    ap = shared()
    if not ap.set_up(data):
        return False
    target = data / "doctor.json"
    tmp = data / ("doctor.json.%d.tmp" % os.getpid())
    # On Windows a rename is refused while another program holds doctor.json open: tried again
    # 20 times, 10 ms apart; when the last try fails, the temporary file goes and the error is
    # the caller's
    try:
        tmp.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        for attempt in range(20):
            try:
                os.replace(str(tmp), str(target))
                return ap.write_then_look(data, target)
            except PermissionError:
                if attempt == 19:
                    raise
                time.sleep(0.01)
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass


def main(argv: list) -> int:
    if len(argv) != 1 or not argv[0]:
        print("usage: doctor.py <data folder>", file=sys.stderr)
        return 2
    if sys.version_info < (3, 9):
        print("this Python is older than 3.9", file=sys.stderr)
        return 3
    report = {"python": "%d.%d" % sys.version_info[:2], "python_path": sys.executable or None}
    # the login shell first: the agents' folders below depend on its two values
    if not WINDOWS:
        SHELL["state"], SHELL["values"] = shell_values()
    report["shell_env"] = SHELL["state"]
    report["claude_config_dir"] = SHELL["values"].get("CLAUDE_CONFIG_DIR")
    report["codex_home"] = SHELL["values"].get("CODEX_HOME")
    report.update(run_checks())
    report["claude_by"] = found_by("claude", claude_dir()) if report.get("claude") else None
    report["codex_by"] = found_by("codex", codex_dir()) if report.get("codex") else None
    print(json.dumps(report))
    sys.stdout.flush()
    try:
        write_report(Path(argv[0]), report)
    except (OSError, ImportError) as exc:
        print("doctor.json could not be written: %s" % exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
