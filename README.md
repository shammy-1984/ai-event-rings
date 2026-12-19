# AI Event Rings

AI Event Rings for Tern: live rings for your AI agents in Tern, with a look to match: glass panes and cut-corner frames.

## Who it is for

Anyone who runs Claude Code or Codex in Tern and wants to see, at a glance, what each agent is doing, in a look made to match.

![The look on a desk, with made-up words](docs/desk.webp)

![The rings tab, with made-up calls running](docs/rings.webp)

The pictures show a test copy of Tern with made-up words.

Not made or endorsed by Stencil.

## What it needs

- Tern, in its closed beta.
- For the live parts (the rings and the orange frame): Python 3.9 or later, and Claude Code or Codex.
- The look itself needs neither.

## Install

```
tern plugin install github.com/shammy-1984/ai-event-rings
```

Nothing changes yet. Open the setup page: Tern's command list, then "Open setup" in the group "AI Event Rings".

To update, run the same line with `--force`:

```
tern plugin install github.com/shammy-1984/ai-event-rings --force
```

If the setup page shows only a short notice, install the plugin again with the update line on this page, then open setup.

## What it changes, and how to put it back

Nothing changes until you click on the setup page, and every change is listed there before it is made. Your old values are saved first.

- Tern's settings: `theme`, `theme_dark`, `material`, `opacity`, `blur`, the three font family settings, `font_size`, `font_weight` and `ui_font_size`. The font change is offered only when JetBrains Mono is on your machine.
- The theme file `ai-event-rings.css`, copied into Tern's themes folder.
- For the live parts: lines added to Claude Code's `settings.json` and to Codex's `hooks.json`, last in each event. Your own lines stay, and stay first. Where you have no Claude Code status line of your own, it also sets one, which the vitals read. Codex skips new lines until you trust them.
- It never touches your other plugins.

"Put everything back" on the setup page puts back each Tern setting, takes out only the plugin's own lines, removes the theme file and empties the record of ring events. A value you changed by hand after the plugin set it is left alone, and the page names it. Left: the plugin's own folder, and an empty data folder that Tern keeps. If you made your own `private.json`, it stays.

Then remove it:

```
tern plugin remove ai-event-rings
```

Removed it before "Put everything back"? The settings and the added lines are still there. Install it again, press "Put everything back", then remove it.

## The parts

- The look: the colors, the glass, the pane frames, the tab bar and the restyled menus, with an optional font change.
- The rings tab: live rings for your AI agents, from Claude Code and Codex.
- The orange "asks you" frame on a pane, while an agent waits for your answer. After you answer No, the orange frame stays until your next message.
- The vitals: rows you pick, such as a disk's free space, the graphics card's load, this chat's context and your Claude week use.
- The setup page, where every change is listed before it is made.
- "Put everything back", the way back.
- The daily version check, which you can switch off.

## What a test proved

Tested on Tern 0.9.58 on Windows, Tern 0.9.58 on a Mac, Tern 0.9.45 on Linux.

<!-- The table below is written from tested.json by the page maker. Never edit it by hand. -->

| Part | Windows | Mac | Linux |
|---|---|---|---|
| The look | proven | not proven yet | proven |
| The rings tab | proven | proven | proven |
| The live events from Claude Code | proven | proven | proven |
| The live events from Codex | proven | not proven yet | not proven yet |
| The orange "asks you" frame | not proven yet | not proven yet | proven |
| The vitals | proven | proven | proven |
| The setup page | proven | proven | proven |
| "Put everything back" | proven | proven | proven |
| The daily version check | proven | proven | proven |

<!-- End of the table written from tested.json. -->

"proven" means a test of that part passed on that system. "not proven yet" means no test of it has passed there yet.

- On Windows, 1 of 9 parts reads "not proven yet". If you use Windows, please try it and post what you see on this page.
- On a Mac, 3 of 9 parts read "not proven yet". If you use a Mac, please try them and post what you see on this page.
- On Linux, 1 of 9 parts reads "not proven yet". If you use Linux, please try it and post what you see on this page.

## What it runs, contacts and writes

It runs:

- Its own small Python scripts in `helpers/`, with the Python it finds on your machine: `doctor.py`, `ring_helper.py`, `append.py`, `vitals_helper.py`, `status_line.py`. Each line it adds to Claude Code or Codex runs `ring_helper.py` once per event, and never makes a tool call wait.
- `py -3`, `python` or `python3`, to find a Python. On a Mac it first runs `xcode-select -p`, to see whether Apple's developer tools are there.
- On a Mac and Linux, your login shell, once at each machine check, to read only where Claude Code and Codex keep their settings (`CLAUDE_CONFIG_DIR` and `CODEX_HOME`).
- `tern`, to tick the rings tab and list its panes, and to see whether another Tern window is still open, and `tern --version`, to read Tern's version.
- `nvidia-smi`, only where it is found, for the graphics card's vitals.
- `fc-list` on Linux, to see whether JetBrains Mono is there.

It contacts one host, GitHub's: `raw.githubusercontent.com`, once a day, to read the plugin's own version line. It sends nothing about you. The setup page lists this before it first runs, and its switch "Ask GitHub once a day if a newer version exists." turns it off. Nothing else leaves your machine.

It writes only: Tern's settings and the theme file, the lines in Claude Code and Codex above, Tern's own store for the plugin, and these files in its data folder:

`calls.jsonl`, `born.json`, `hues.json`, `readings.json`, `record.json`, `setup-ask.json`, `rows-ask.json`, `doctor.json`, `host-log.txt`, `window-log.txt`, `commands-log.jsonl`, `setup-log.txt`, `record-log.txt`, `rings-log.txt`, `vitals-log.txt`, `helper-starts.json`, `helper-chats.json`, `helper-panes.json`, `helper-frame-<pane>.json`, `helper-log.txt`, `vitals-state.json`, `vitals-helper-log.txt`, `rings-window-log.txt`, `version-log.txt`, `version-window-log.txt`, `theme-wait-beat.json`, `set-up.json`, `kv.json`.

The data folder is `plugin-data/ai-event-rings` inside Tern's own folder: `%LOCALAPPDATA%\Tern` on Windows, `~/Library/Application Support/Tern` on a Mac, `$XDG_STATE_HOME/tern` (else `~/.local/state/tern`) on Linux, or `$TERN_CONFIG_DIR` where that is set.

An optional `private.json` of your own in the data folder sets the rings tab's header and the line under it; with none they read "AI EVENT RINGS" and "CONNECTED".

## Tern on a phone

The theme does not reach Tern on a phone.

## What is not promised

No fix date is promised. Only the newest version gets fixes.

## A problem

Post a problem on this page with the problem form. It asks for your system, your Tern version and the plugin version. A security problem goes through the private road in `SECURITY.md`, never a public issue.

## Changes from other people

Changes sent by other people are read as reports. None is merged without the owner's yes.

## License

MIT, by shammy-1984. See `LICENSE`.
