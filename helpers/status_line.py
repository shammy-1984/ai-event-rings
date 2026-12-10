"""AI Event Rings: a Claude Code status line that feeds the vitals.

Claude Code runs this as its status line command and hands it a JSON object on standard input.
It prints one short line, and, inside a Tern pane only (TERN_PANE a whole number), writes two
readings into the plugin's readings.json (through a temporary file and a rename, by
vitals_helper.py beside it, so only while the plugin is set up and with the look after the write):

    context  this chat's context: value the tokens used, total the context's size, shape "ring",
             pane the Tern pane the chat runs in
    week     this account's use of its week's limit, in percent, shape "bar"; written only when
             Claude Code hands a week reading (an account with no limits hands none)

The fields read: context_window.total_input_tokens, context_window.context_window_size,
rate_limits.seven_day.used_percentage and model.display_name. A count of 0 (before the first
answer) is no reading and is not written. The whole run is cut at a short time limit, and it
always exits 0, so the status line never breaks because of the plugin.
Python's own library only, Python 3.9 or later, the same file on Windows, a Mac and Linux.
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys
import threading
import time
from pathlib import Path

LIMIT_S = 2.0
HERE = Path(__file__).resolve().parent


def number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value:
        return None
    return value


def dig(obj, *keys):
    for key in keys:
        obj = obj.get(key) if isinstance(obj, dict) else None
    return obj


def short(n: float) -> str:
    return "%dk" % round(n / 1000) if n >= 1000 else str(int(n))


def the_line(payload: dict) -> str:
    """The one line Claude Code shows: the model, the context used and the week's use."""
    parts = []
    model = dig(payload, "model", "display_name")
    if isinstance(model, str) and model.strip():
        parts.append(model.strip()[:40])
    used = number(dig(payload, "context_window", "total_input_tokens"))
    size = number(dig(payload, "context_window", "context_window_size"))
    if used and size and size > 0:
        parts.append("context %d%%" % round(100 * used / size))
    week = number(dig(payload, "rate_limits", "seven_day", "used_percentage"))
    if week is not None:
        parts.append("week %d%%" % round(week))
    return " · ".join(parts)


def readings(payload: dict, pane: int, now: float) -> dict:
    """The entries this status line writes, from what Claude Code handed it."""
    out = {}
    used = number(dig(payload, "context_window", "total_input_tokens"))
    size = number(dig(payload, "context_window", "context_window_size"))
    if used and used > 0 and size and size > 0:
        out["context"] = {"value": int(used), "unit": "tokens", "total": int(size),
                          "shape": "ring", "pane": pane, "read": round(now)}
    week = number(dig(payload, "rate_limits", "seven_day", "used_percentage"))
    if week is not None:
        out["week"] = {"value": round(max(0.0, min(100.0, float(week))), 1), "unit": "%",
                       "shape": "bar", "read": round(now)}
    return out


def neighbour():
    """vitals_helper.py beside this file, loaded by its own path (never by sys.path)."""
    path = HERE / "vitals_helper.py"
    spec = importlib.util.spec_from_file_location("ai_event_rings_vitals_helper", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def write(payload: dict) -> None:
    pane = os.environ.get("TERN_PANE", "")
    if not pane.isdigit():
        return  # not a Tern pane: nothing is written
    try:
        helper = neighbour()
    except (OSError, ImportError, SyntaxError) as exc:
        sys.stderr.write("status_line: vitals_helper.py beside it did not load: %s\n" % exc)
        return
    data = helper.data_folder()
    try:
        helper.write_entries(data, readings(payload, int(pane), time.time()))
    except Exception as exc:  # noqa: BLE001 - one plain line, and no failure for the caller
        helper.log(data, "the status line could not write its readings: %s" % exc)


def main() -> int:
    try:
        payload = json.loads(sys.stdin.read() or "{}")
    except ValueError:
        payload = {}
    if not isinstance(payload, dict):
        payload = {}
    try:
        sys.stdout.reconfigure(encoding="utf-8")  # the "·" reads the same on every system
    except (AttributeError, ValueError):
        pass
    print(the_line(payload))
    sys.stdout.flush()
    t = threading.Thread(target=write, args=(payload,), daemon=True)
    t.start()
    t.join(LIMIT_S)
    return 0


if __name__ == "__main__":
    try:
        main()
    finally:
        os._exit(0)
