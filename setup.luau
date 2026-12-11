-- setup.luau: the setup page, drawn with Tern's `prefs` node, three pages in its nav:
--
--   Setup                     the changes the look makes, in three switch rows (the node has no
--                             tick box): the theme, the glass and the font, each naming its
--                             settings; "Turn the look on", the font, a light Tern, the other
--                             plugins.
--   Live parts                what the check of this machine found, the lines the live parts add,
--                             and the vitals rows a person picks ("Vitals: pick your rows").
--   Updates and the way back  a newer Tern than the tested one, the daily check's switch, and
--                             "Put everything back".
--
-- Halves. The page is a block, so it lives in the host half (M.host). Tern's own settings can be
-- read only in the window half (cx.settings), and the record module's four functions run there
-- too. So the window half (M.window) reads what the page needs and hands it to each open setup
-- page as one action event, `facts`:
--   { theme, light, maybe_light, others (how many are on), others_installed, os, record (true
--     when the record module loaded), plan, status, live (where the live lines go and what
--     they run, see live_plan), verb?, result? }
-- and the page asks the window half to act by writing `setup-ask.json` in the plugin's data
-- folder ({ verb = "apply" | "back" | "lines" | "facts", choice }) and opening that file: the window half
-- claims the open, so nothing else opens it, and answers with a new `facts` event. The page's
-- buttons stay off until the window half has answered once, so an ask never goes unclaimed.
--
-- Files the page reads in the data folder:
--   doctor.json  what the check of this machine found: { python = "3.12" or null, python_path
--                (the full path of that Python, which the live lines run), claude, codex,
--                nvidia, font, status_line (booleans), tern = "0.9.40" }. Written only while
--                the plugin is set up; missing, the page reads the answer the host half keeps in
--                memory, and with neither it says the check has not run yet. The page's asks
--                carry that answer to the window half. With no Python, claude and codex are null ("cannot
--                tell"), never read as "not found"; "Check again" on Live parts runs the check
--                again (the host half's ctx.check_machine).
-- and in the plugin's own folder, tested.json (the Tern version tested, and per system per part
-- proven, not_proven or cannot_run).
--
-- Every choice is kept in Tern's store for the plugin (tern.kv), written only here and only on a
-- person's click: `parts`, `changes`, `rows`, `check`, `format`, and `check_listed` once a click
-- has shown the daily check's line and its switch (the check is on until a click turns it off).
-- Each choice sets the plugin up first (record.set_up_now: set-up.json, then doctor.json from the
-- host half's memory, then check_listed when the page has shown the Setup or Updates page), because no
-- file or store write lands while the plugin is not set up (record.luau's gate).
-- One more writer of `rows`: the hidden command `add-rows` (the row action, near M.window), which
-- adds reading rows a program of the person's own asks for, only while the plugin is set up.
local tern = tern or require("tern")
local ui = tern.ui

local M = {}

-- The host half's ctx (host.luau), given at M.host: its machine check and the check's last answer.
local HOST_CTX = nil

local KIND = "ai-event-rings.setup"
local ASK = "setup-ask.json"
local FORMAT = 1
local FONT_PAGE = "https://www.jetbrains.com/lp/mono/"
local REMOVE_LINE = "tern plugin remove ai-event-rings"
-- The changes the look may make, in three switch rows. The store keeps one choice per change
-- (`changes`, by settings key, and `theme_file`); a click on a row writes each of its changes, and
-- a row is on while none of its changes is false. So the record still gets one choice per key.
local ROWS = {
	{ id = "theme", short = "Theme", walk = "Copy the theme file into Tern's themes folder, and pick it.",
		keys = { "theme", "theme_dark", "theme_file" } },
	{ id = "glass", short = "Glass",
		walk = "See-through glass: three Tern settings (material, opacity, blur).",
		keys = { "material", "opacity", "blur" } },
	{ id = "font", short = "Font", walk = "Font: JetBrains Mono 15, in six Tern settings.",
		keys = { "font_family", "code_font", "ui_font", "font_size", "font_weight", "ui_font_size" } },
}
local THEME_ROW = ROWS[1]
-- the parts tested.json names that draw on the screen, in the page's words
local DRAWN = {
	{ id = "look", words = "the look" },
	{ id = "rings_tab", words = "the rings tab" },
	{ id = "orange_frame", words = "the orange frame" },
	{ id = "vitals", words = "the vitals" },
	{ id = "setup", words = "the setup page" },
}
local COUNT = { "One part", "Two parts", "Three parts", "Four parts", "Five parts" }

-- Every line a person reads on the page. Tern draws a prefs row's label in sentence case (a
-- capital after the first letter goes small: "Tern" reads "tern"), and its hint and its disabled
-- reason as written; so a row's label is a short name, and each full line is its hint.
local L = {
	name_font = "Font",
	name_dark = "Dark look",
	name_others = "Other plugins",
	name_found = "Found on this machine",
	name_context = "Context",
	name_gpu = "Graphics card",
	name_disk = "Free space",
	name_newer = "Version tested",
	name_check = "Daily check",
	name_remove = "Remove",
	name_removed = "Removed it first",
	title = "AI Event Rings",
	lead_setup = "Each change is listed first. Leave a switch on to make that change.",
	lead_live = "What this machine has, and the vitals rows you pick.",
	lead_updates = "A newer Tern or a newer look, and the one step back.",
	head_changes = "Turning the look on changes these",
	font_none = "Font: JetBrains Mono is not on this machine. The look uses your own font until you"
		.. " install it.",
	font_link = "Open the font's page",
	name_font_page = "Font page",
	font_unknown = "Font: not checked on this machine yet, so the font change is left out.",
	-- each change in a row's hint: its value now and the value the look sets
	key_now = "%s: now %s; the look sets %s.",
	key_unset = "%s: not set now; the look sets %s.",
	file_absent = "The theme file: not in Tern's themes folder now; the look copies it there.",
	file_present = "The theme file: one is in Tern's themes folder now; the look puts its own in its"
		.. " place.",
	light = "This look is dark. Your Tern is set to light. Turning the look on makes this Tern dark,"
		.. " and the way back restores light.",
	maybe_light = "This look is dark. Your Tern follows your computer's light or dark setting, so it"
		.. " may be light now. Turning the look on makes this Tern dark, and the way back sets it to"
		.. " follow your computer again.",
	others_none = "Your other plugins: none installed.",
	others_some = "Your other plugins: %d on. They stay on.",
	others_mixed = "Your other plugins: %d on and %d off. Each stays as it is.",
	others_off = "Your other plugins: %d installed, none on. They stay as they are.",
	never_off = "This plugin never turns another plugin off.",
	check_line = "Once a day this plugin asks GitHub if a newer version exists. Its switch is on the"
		.. " Updates page.",
	turn_on = "Turn the look on",
	is_on = "The look is on",
	saved = "Your old values are saved.",
	no_record = "This page cannot make changes yet: a part of the plugin did not load.",
	waiting = "Reading this Tern's settings. The buttons turn on once that is done.",
	head_live = "Rings and the orange frame",
	found_both = "Found: Python %s, Claude Code, Codex.",
	found_claude = "Found: Python %s, Claude Code. Codex not found, so the rings show Claude Code only.",
	found_codex = "Found: Python %s, Codex. Claude Code not found, so the rings show Codex only.",
	found_no_python = "No Python found, so the rings and the orange frame cannot run. The look itself"
		.. " still works.",
	found_no_agent = "Found: Python %s. No Claude Code or Codex found, so nothing is added. The look"
		.. " itself still works.",
	found_agents_unknown = "Found: Python %s. Whether Claude Code or Codex is here was not checked"
		.. " yet.",
	doctor_none = "The check of this machine has not run yet.",
	-- the control beside the found line, while it names something missing
	check_again = "Check again",
	checking = "Checking this machine again.",
	check_busy = "A check of this machine is already running.",
	check_nothing_new = "Checked again: nothing new was found.",
	check_still = "The check is still running; press Check again in a minute.",
	check_none = "This machine cannot be checked again from here.",
	needs_python = "Needs Python, which is not on this machine.",
	needs_agent = "Needs Claude Code or Codex, and neither is on this machine.",
	needs_agent_unknown = "Needs Claude Code or Codex, which the check has not looked for yet.",
	-- the lines box on Live parts: one row per settings file, what it adds, and its two buttons
	name_lines_claude = "Claude",
	name_lines_codex = "Codex",
	name_lines_status = "Status line",
	name_lines_own = "Your lines",
	name_lines_trust = "Codex trust",
	name_lines_none = "Nothing to add",
	name_lines_rings = "Rings tab",
	name_lines_refused = "Cannot add",
	lines_adds = "It adds %d lines to %s",
	lines_no_codex = "Codex is not on this machine, so nothing is added for it.",
	lines_no_claude = "Claude Code is not on this machine, so nothing is added for it.",
	lines_status_own = "You have your own Claude Code status line. It stays, and the vitals row that"
		.. " needs it is hidden.",
	lines_sets_status = "It sets the Claude Code status line, which the vitals read.",
	lines_own = "Your own lines stay, and stay first.",
	lines_trust = "Codex skips new lines until you trust them. The next time Codex starts, it asks"
		.. " you to review its hooks: trust these there, or later from Codex's /hooks command.",
	lines_none = "Nothing to add: no Claude Code or Codex on this machine.",
	lines_none_rings = "The rings tab says so, and shows how to set one up.",
	lines_refused = "The path of Python or of the plugin's folder holds a character the line cannot"
		.. " carry, so nothing can be added.",
	add = "Add them",
	show = "Show me the lines first",
	shown_claude = "%s, added last in each event:",
	shown_codex = "%s:",
	shown_script = "Each line runs one small script inside the plugin's own folder.",
	shown_claude_runs = "Claude Code runs: %s",
	shown_codex_runs = "Codex runs: %s",
	shown_status_runs = "The Claude Code status line runs: %s",
	added = "Added. A ring ticks on your next tool call.",
	added_to = "Added to %s.",
	not_added = "Could not add the plugin's lines to %s, so nothing in that file changed.",
	-- why, under not_added, by the cause record.apply gives (see added_lines)
	cause_locked = "Another program has it open, or it is set so it cannot be changed. Close that"
		.. " program, or allow changes to the file, then press Add them again.",
	cause_not_settings = "It is not a settings file the plugin can read: it is not valid JSON, or"
		.. " its hooks are laid out another way. Fix it in an editor, then press Add them again.",
	cause_folder = "Its folder is not there and could not be made. Make the folder, then press Add"
		.. " them again.",
	cause_folder_locked = "Its folder is set so it cannot be changed, so the file could not be made"
		.. " there. Allow changes to the folder, then press Add them again.",
	cause_splice = "The plugin could not fit its lines into this file without breaking it, so it"
		.. " left the file as it was. This is a fault in the plugin, not in your file: please"
		.. " report it on the plugin's GitHub page.",
	-- with the agent's name, the folder looked in, and the agent's name twice more
	cause_agent_folder = "%s was found, but not its folder: the plugin looked in %s and made"
		.. " nothing, because %s may keep its settings in another folder. Open %s once, or start"
		.. " Tern from the shell that names its folder, then press Add them again.",
	head_vitals = "Vitals: pick your rows",
	row_context = "This chat's context, and your Claude week use.",
	row_context_hidden = "This chat's context: hidden, because your own status line stays.",
	row_gpu = "Graphics card load and memory (NVIDIA card found).",
	row_gpu_none = "Graphics card: no NVIDIA card found, so this row is hidden.",
	row_disk = "Free space on: %s (add a drive or a network share).",
	row_own = "Free space on: %s",
	row_add = "Add a drive or a network share",
	row_add_hint = "Type its path, then press Enter.",
	head_newer = "After a Tern update",
	newer = "Your Tern is %s. This look was tested on %s. %s may look off: %s.",
	newer_none = "Your Tern is %s. This look was tested on %s. No part was proven on this system yet.",
	head_check = "A newer version of the look",
	check = "Ask GitHub once a day if a newer version exists.",
	-- the daily check's two lines beside its switch: the newer version (the walk's words, the
	-- update line as the version module gives it) and when GitHub last answered
	name_latest = "Newer version",
	latest = "Version %s is out. To update, run: %s",
	name_answer = "Last answer",
	answer_at = "GitHub last answered on %s.",
	answer_none = "GitHub has not answered yet.",
	head_back = "The way back",
	back = "Put everything back",
	back_settings = "Tern settings: your old values are back",
	back_lines_out = "Claude Code and Codex: the plugin's lines are out, yours untouched",
	back_lines_none = "Claude Code and Codex: nothing of the plugin's was there",
	back_theme = "theme file: removed",
	back_calls = "the record of ring events: emptied",
	back_left = "Left: the plugin's own folder, and an empty data folder that Tern keeps.",
	back_left_private = "Left: the plugin's own folder, and the data folder that Tern keeps, empty but for your own private.json.",
	back_folder = "The data folder: %s",
	back_hand = "Left as you set it: %s (now %s).",
	back_hand_file = "Left as you changed it: the theme file at %s",
	back_hand_status = "Left as you set it: the Claude Code status line in %s.",
	back_hand_line = "Left as you changed it: the plugin's %s line in %s.",
	back_settings_some = "Tern settings: your old values are back for %s",
	back_not = "Not put back: %s. %s",
	back_why_setting = "Tern did not take the old value back.",
	back_why_file = "The theme file could not be taken out of Tern's themes folder.",
	back_lines_out_of = "The plugin's lines are out of %s, yours untouched.",
	back_not_lines = "Not put back: the plugin's lines in %s. They could not be taken out of that file.",
	back_try_again = "Press \"Put everything back\" to try again.",
	back_nothing = "Nothing was turned on, so nothing needs putting back.",
	back_missing = "The saved record of your old values is missing, so nothing was changed.",
	back_unreadable = "The saved record of your old values cannot be read, so nothing was changed.",
	back_manual_head = "The look sets the values below. To have your own back, change them in Tern's"
		.. " settings and remove the theme file.",
	back_manual = "%s: the look sets %s.",
	back_manual_file = "The theme file the look places: %s",
	apply_failed = "Not changed: %s",
	-- while the record waits for Tern to list the theme, and when it gave up (the record's `wait`)
	wait_theme = "Waiting for Tern to list the theme, then the look turns on.",
	not_made = "Not made: %s. %s",
	try_again = "Press \"Turn the look on\" to try again.",
	-- in place of try_again when the saved record cannot be read: trying again cannot work
	record_next = "Trying again will not work while the saved record cannot be read. \"Put everything"
		.. " back\" lists each value the look sets, so you can change them by hand.",
	why_unlisted = "Tern did not list the theme file in time, so it keeps its old value.",
	why_refused = "Tern did not take the new value, so it keeps its old value.",
	why_file = "The theme file could not be copied into Tern's themes folder.",
	why_line = "The plugin's line could not be added to this file.",
	why_record = "The saved record of your old values cannot be read, so nothing was changed.",
	why_needs_file = "It needs the theme file. Leave the theme row on to make it.",
	why_needs_failed_file = "It needs the theme file, which could not be copied into Tern's themes folder.",
	why_closed = "Tern was closed while it waited for the theme file, so it keeps its old value.",
	why_other = "This change was not made.",
	remove = "To remove the plugin, run:",
	removed_before = "Removed it before \"Put everything back\"?",
	removed_fix = "The settings and the added lines are still there. Install it again, press"
		.. " \"Put everything back\", then remove it.",
}

-- ------------------------------------------------------------------ small reads

local function read_json(path, max)
	local ok, raw = pcall(tern.fs.read, path, max or 262144)
	if not ok or type(raw) ~= "string" then return nil end
	local okd, value = pcall(tern.json.decode, raw)
	if okd and type(value) == "table" then return value end
	return nil
end

local function kv(key)
	local ok, value = pcall(tern.kv.get, key)
	if ok then return value end
	return nil
end

local function keep(key, value)
	pcall(tern.kv.set, key, value)
	pcall(tern.kv.set, "format", FORMAT)
end

local function plain(value)
	if value == nil or value == tern.json.null then return "not set" end
	return tostring(value)
end

-- "0.9.44" -> { 0, 9, 44 }; nil when it holds no number
local function version_of(text)
	if type(text) ~= "string" then return nil end
	local out = {}
	for n in string.gmatch(text, "%d+") do table.insert(out, tonumber(n)) end
	if #out == 0 then return nil end
	return out
end

local function newer(a, b)
	for i = 1, math.max(#a, #b) do
		local x, y = a[i] or 0, b[i] or 0
		if x ~= y then return x > y end
	end
	return false
end

local function system()
	local os_name = tern.runtime and tern.runtime.os or ""
	if os_name == "macos" then return "mac" end
	if os_name == "linux" then return "linux" end
	return "windows"
end

-- ------------------------------------------------------------------ the live lines
--
-- Each line runs the Python the check of this machine found (doctor.json's `python_path`) with
-- -I on the ring helper in the installed plugin folder, `--codex` after it for Codex. One group
-- per event, added last in that event's list: { "hooks": [ { type, command, async, timeout } ] },
-- and for Claude Code's Notification the matcher idle_prompt.

local CLAUDE_EVENTS = { "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
	"UserPromptSubmit", "Stop", "PostToolBatch", "Notification" }
local CODEX_EVENTS = { "PreToolUse", "PostToolUse", "PostModelRequest", "Stop", "UserPromptSubmit" }
local MATCHER = { Notification = "idle_prompt" }
local LINE_TIMEOUT_S = 10

-- The command quoted for /bin/sh (a Mac and Linux): each part in single quotes.
local function sh_quote(s)
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

-- A word both of Windows' shells for a hook (PowerShell and Git Bash) read as one bare word: it
-- starts with a letter or digit and holds no space and nothing either shell treats as its own.
local function bare_word(s)
	return string.match(s, "^[%w][%w/:._%-+~]*$") ~= nil
end

-- (command or nil, why) for one system. `python` and `dir` are as the system writes them.
-- Windows, one line for both shells: the script in double quotes, everything with forward
-- slashes. The program goes bare when it can; a program path with a space (or anything else a
-- bare word cannot hold) is reached by changing to its folder first, the same in both shells:
--   cd "<folder>"; ./python.exe -I "<script>"
-- PowerShell runs a quoted first word as a string, never a program, so the program is never
-- quoted. A double quote, a dollar sign, a backtick or a control character cannot be carried in
-- double quotes by both shells, so such a path gives no line.
-- `script_name` is the helper the line runs, the ring helper when nil (the status line runs
-- status_line.py, quoted the same way).
local function line_command(sys_name, python, dir, codex, script_name)
	if type(python) ~= "string" or python == "" or type(dir) ~= "string" or dir == "" then
		return nil, "missing"
	end
	local tail = codex and " --codex" or ""
	local helper = "/helpers/" .. (script_name or "ring_helper.py")
	if sys_name ~= "windows" then
		local script = string.gsub(dir, "/+$", "") .. helper
		return sh_quote(python) .. " -I " .. sh_quote(script) .. tail
	end
	local py = string.gsub(python, "\\", "/")
	local script = string.gsub(string.gsub(dir, "\\", "/"), "/+$", "") .. helper
	local unsafe = "[\"$`%c]"
	if string.find(script, unsafe) or string.find(py, unsafe) then return nil, "unsafe" end
	if bare_word(py) then
		return py .. " -I \"" .. script .. "\"" .. tail
	end
	local folder, program = string.match(py, "^(.*)/([^/]+)$")
	if not folder or not bare_word(program) then return nil, "unsafe" end
	if folder == "" or string.sub(folder, -1) == ":" then folder = folder .. "/" end
	return "cd \"" .. folder .. "\"; ./" .. program .. " -I \"" .. script .. "\"" .. tail
end

-- One event's group as one line of JSON text, keys in a fixed order, so the same line is the
-- same bytes every time (the way back finds it by its text).
local function group_text(event, command)
	local entry = "{\"type\":\"command\",\"command\":" .. tern.json.encode(command)
		.. ",\"async\":true,\"timeout\":" .. LINE_TIMEOUT_S .. "}"
	local matcher = MATCHER[event]
	return "{" .. (matcher and ("\"matcher\":" .. tern.json.encode(matcher) .. ",") or "")
		.. "\"hooks\":[" .. entry .. "]}"
end

-- Claude Code's statusLine value as one line of JSON text, keys in a fixed order.
local function status_text(command)
	return "{\"type\":\"command\",\"command\":" .. tern.json.encode(command) .. "}"
end

local function slashes(path)
	if system() == "windows" then return (string.gsub(path, "\\", "/")) end
	return path
end

local function home_dir()
	local h = system() == "windows" and (tern.getenv("USERPROFILE") or tern.getenv("HOME"))
		or tern.getenv("HOME")
	if type(h) ~= "string" or h == "" then return nil end
	return (string.gsub(slashes(h), "/+$", ""))
end

-- A file's path as the page shows it: the home folder written as ~.
local function shown_path(path, home)
	path = slashes(path)
	if home then
		local head = string.sub(path, 1, #home + 1)
		local same = system() == "windows" and string.lower(head) == string.lower(home .. "/")
			or head == home .. "/"
		if same then return "~/" .. string.sub(path, #home + 2) end
	end
	return path
end

-- The files the lines go in: Claude Code's settings.json and Codex's hooks.json, in the folder
-- named by CLAUDE_CONFIG_DIR or CODEX_HOME as the person's login shell gives it (the check of
-- this machine asks that shell on a Mac and Linux: a Tern started from the Dock or a desktop
-- launcher does not see a value set only in a shell start-up file), else as Tern's own
-- environment gives it, else the home folder's .claude or .codex. Returns the file's path, its
-- folder, and whether that folder is the home folder's default (no value named it).
local function agent_file(named, env_name, default_dir, file, home)
	local dir = type(named) == "string" and named ~= "" and named or tern.getenv(env_name)
	local default = false
	if type(dir) ~= "string" or dir == "" then
		if not home then return nil end
		dir, default = home .. "/" .. default_dir, true
	end
	dir = string.gsub(slashes(dir), "/+$", "")
	return dir .. "/" .. file, dir, default
end

-- What the live parts page offers, from the check of this machine:
--   { found (the check has run), python, claude, codex, status_line, refused,
--     files = { { agent = "claude" | "codex", path, shown, events, command, status, folder,
--                 keep_dir } } }
-- `folder` is the file's folder as the page shows it; `keep_dir` is true when that folder must
-- not be made if it is missing (see the guard below).
-- `files` holds a file only for an agent the check found, and only when the line can be made.
-- Claude Code's file also carries `status` = { command, entry } (the status line the plugin
-- sets) while the person has no status line of their own.
local function live_plan(doctor)
	local p = { found = type(doctor) == "table", files = {} }
	if not p.found then return p end
	-- the lines need the Python's full path, which the check writes beside its version
	p.python = type(doctor.python) == "string" and doctor.python ~= ""
		and type(doctor.python_path) == "string" and doctor.python_path ~= ""
	p.claude, p.codex = doctor.claude == true, doctor.codex == true
	-- not found, as the check said it: null ("cannot tell", the check ran with no Python) is not
	-- "not found"
	p.claude_off, p.codex_off = doctor.claude == false, doctor.codex == false
	p.status_line = doctor.status_line == true
	if not p.python or not (p.claude or p.codex) then return p end
	local home = home_dir()
	local dir = tern.plugin.dir
	-- The shell's answer counts only when the check says it read the shell ("read"); on Windows
	-- there is no such read ("not_asked"), and it may have failed.
	local shell_read = doctor.shell_env == "read"
	for _, a in ipairs({
		{ agent = "claude", on = p.claude, env = "CLAUDE_CONFIG_DIR", dir = ".claude", file = "settings.json",
			events = CLAUDE_EVENTS, named = doctor.claude_config_dir, by = doctor.claude_by },
		{ agent = "codex", on = p.codex, env = "CODEX_HOME", dir = ".codex", file = "hooks.json",
			events = CODEX_EVENTS, named = doctor.codex_home, by = doctor.codex_by },
	}) do
		if a.on then
			local command = line_command(system(), doctor.python_path, dir, a.agent == "codex")
			local path, folder, default = agent_file(shell_read and a.named or nil, a.env, a.dir,
				a.file, home)
			if not command or not path then
				p.refused = true
			else
				-- The guard: the default folder, with no shell answer to confirm it, for an agent
				-- the check found only by its command. That folder may not be the agent's, so the
				-- add makes no missing folder there (record.luau's keep_dir).
				local file = { agent = a.agent, path = path, shown = shown_path(path, home),
					events = a.events, command = command, folder = shown_path(folder, home),
					keep_dir = default and not shell_read and a.by == "command" }
				if a.agent == "claude" and not p.status_line then
					local sc = line_command(system(), doctor.python_path, dir, false, "status_line.py")
					if sc then file.status = { command = sc, entry = status_text(sc) } end
				end
				table.insert(p.files, file)
			end
		end
	end
	if p.refused then p.files = {} end
	return p
end

-- ------------------------------------------------------------------ the store

local function stored_parts()
	local parts = kv("parts")
	local out = { look = false }
	if type(parts) == "table" then
		for name in pairs(out) do out[name] = parts[name] == true end
	end
	return out
end

local function stored_changes()
	local changes = kv("changes")
	if type(changes) == "table" then return changes end
	return {}
end

local function stored_rows()
	local rows = kv("rows")
	local out = {}
	if type(rows) == "table" then
		for _, r in ipairs(rows) do
			if type(r) == "table" and type(r.name) == "string" and type(r.kind) == "string" then
				table.insert(out, { name = r.name, kind = r.kind, path = r.path })
			end
		end
	end
	return out
end

local function keep_rows(rows)
	local list = tern.json.array()
	for _, r in ipairs(rows) do
		table.insert(list, { name = r.name, kind = r.kind, path = r.path })
	end
	keep("rows", list)
end

-- ------------------------------------------------------------------ host half: the page

-- The vitals rows this page offers, each { id, name, kind, path, label, hidden, also }. `also`
-- holds the store rows the same tick box writes beside its own: the context box writes the
-- status line's two readings, this chat's context and the week's use.
local function offered(doctor)
	local disk = system() == "windows" and "C:" or "/"
	local own_line = doctor and doctor.status_line == true
	local gpu = doctor and doctor.nvidia == true
	return {
		{ id = "context", name = "Context", kind = "reading", path = "context", short = L.name_context,
			label = own_line and L.row_context_hidden or L.row_context,
			hidden = own_line and L.row_context_hidden or nil,
			also = { { name = "Week use", kind = "reading", path = "week" } } },
		{ id = "gpu", name = "Graphics card", kind = "gpu", short = L.name_gpu,
			label = gpu and L.row_gpu or L.row_gpu_none, hidden = (not gpu) and L.row_gpu_none or nil },
		{ id = "disk", name = disk, kind = "disk", path = disk == "C:" and "C:/" or "/",
			short = L.name_disk, label = string.format(L.row_disk, disk) },
	}
end

local function has_row(rows, name)
	for i, r in ipairs(rows) do
		if r.name == name then return i end
	end
	return nil
end

-- With no Python the check cannot look for Claude Code or Codex (doctor.json holds null for each,
-- "cannot tell"), so the line names Python and claims nothing about them. With a Python, an
-- agent counts as missing only when the check says false.
local function found_line(doctor)
	if not doctor then return L.doctor_none end
	local py = type(doctor.python) == "string" and doctor.python ~= "" and doctor.python or nil
	if not py then return L.found_no_python end
	local claude, codex = doctor.claude == true, doctor.codex == true
	if claude and codex then return string.format(L.found_both, py) end
	if claude then return string.format(L.found_claude, py) end
	if codex then return string.format(L.found_codex, py) end
	if doctor.claude == false and doctor.codex == false then return string.format(L.found_no_agent, py) end
	return string.format(L.found_agents_unknown, py)
end

-- Whether the found line names something missing (no check yet, no Python, or no agent), so the
-- "Check again" control stands beside it.
local function something_missing(doctor)
	if not doctor then return true end
	local py = type(doctor.python) == "string" and doctor.python ~= ""
	return not py or not (doctor.claude == true or doctor.codex == true)
end

-- The line for a Tern newer than the tested one, or nil. tested.json's tern_version is one
-- version per system, { windows = "0.9.40", mac = ..., linux = ... }, as the three-system run
-- writes it (contract section 10, 7 Dec 2026); an older file's single text counts for every
-- system.
local function tested_version(tested)
	local v = tested.tern_version
	if type(v) == "table" then v = v[system()] end
	return type(v) == "string" and v or nil
end

local function newer_line(doctor, tested)
	if not doctor or not tested then return nil end
	local tested_v = tested_version(tested)
	local now, was = version_of(doctor.tern), version_of(tested_v)
	if not now or not was or not newer(now, was) then return nil end
	local here = type(tested[system()]) == "table" and tested[system()] or {}
	local names = {}
	for _, part in ipairs(DRAWN) do
		local row = here[part.id]
		if type(row) == "table" and row.status == "proven" then table.insert(names, part.words) end
	end
	if #names == 0 then return string.format(L.newer_none, doctor.tern, tested_v) end
	return string.format(L.newer, doctor.tern, tested_v, COUNT[#names] or (#names .. " parts"),
		table.concat(names, ", "))
end

-- A row is on while none of its changes is false in the store.
local function row_on(state, row)
	for _, k in ipairs(row.keys) do
		if state.changes[k] == false then return false end
	end
	return true
end

-- The rows as the record takes them: each change of a row gets that row's switch, so what the
-- page shows is what the record does.
local function choice_of(state)
	local changes = {}
	for _, row in ipairs(ROWS) do
		local on = row_on(state, row)
		for _, k in ipairs(row.keys) do changes[k] = on end
	end
	return { changes = changes, font = state.doctor ~= nil and state.doctor.font == true }
end

-- One change in its row's hint: its value now and the value the look sets, never the theme
-- file's text.
local function change_words(change)
	local b = change.before
	local unset = b == nil or b == tern.json.null or b == "was not set" or b == ""
	if change.kind == "theme_file" then return unset and L.file_absent or L.file_present end
	if unset then return string.format(L.key_unset, tostring(change.where), plain(change.set)) end
	return string.format(L.key_now, tostring(change.where), plain(b), plain(change.set))
end

-- The machine check's answer as the host half keeps it in memory (its text), or nil. With nothing
-- set up no doctor.json is written, so the page reads this one.
local function kept_doctor()
	local text = HOST_CTX and HOST_CTX.doctor_text
	return type(text) == "string" and text ~= "" and text or nil
end

local function read_files(state)
	-- doctor.json, or the answer the host half keeps in memory
	state.doctor = read_json(state.data .. "/doctor.json")
	if not state.doctor and kept_doctor() then
		local ok, d = pcall(tern.json.decode, kept_doctor())
		state.doctor = ok and type(d) == "table" and d or nil
	end
	state.tested = read_json(tern.plugin.dir .. "/tested.json")
end

-- Lines of plain words drawn under a section (its `.pf-preview`), as written.
local function lines_after(section, lines)
	if type(lines) ~= "table" or #lines == 0 then return {} end
	local nodes = {}
	for i, line in ipairs(lines) do
		local node = ui.text({ ui.span(line) })
		node.p = node.p or {}
		node.p.key = section .. "-said-" .. i
		table.insert(nodes, node)
	end
	local col = ui.col(nodes)
	col.p = col.p or {}
	col.p.key = section .. "-said"
	col.p.slot = "section:" .. section
	return { col }
end

-- Where "Turn the look on" stands, from the record's answers in the facts:
--   "on"       the record says the look is on and no setting waits (its `wait` is "set" or absent)
--   "waiting"  the record waits for Tern to list the theme before it sets the settings
--   "gave_up"  the wait ended with settings not made
--   "off"      no look on
local function look_state(f)
	local status = f and type(f.status) == "table" and f.status or nil
	if not status or status.on ~= true then return "off" end
	local wait = type(status.wait) == "table" and status.wait or nil
	if not wait or wait.state == "set" then return "on" end
	if wait.state == "waiting" then return "waiting" end
	return "gave_up"
end

-- A change that was not made, in the page's own words: its name, and why from the record's reason,
-- never Tern's own error text, which the record's reason may carry after a colon.
local function change_name(id)
	id = tostring(id)
	if id == "theme_file" then return "the theme file" end
	if id == "apply" then return "the look" end
	if string.sub(id, 1, 5) == "line:" then return "a live line" end
	return id
end

-- `file_failed` is true when the same answer's `failed` holds the theme file: it was ticked and
-- could not be copied, so a setting that needed it says that, never "leave the theme row on".
local function not_made(id, why, file_failed)
	local name = change_name(id)
	why = type(why) == "string" and why or ""
	local reason = L.why_other
	if string.find(why, "needs the theme file, which this turn on left out", 1, true) then
		reason = file_failed and L.why_needs_failed_file or L.why_needs_file
	elseif string.find(why, "was closed before it listed the theme file", 1, true) then
		reason = L.why_closed
	elseif string.find(why, "did not list the theme file", 1, true) then
		reason = L.why_unlisted
	elseif string.find(why, "did not take the setting", 1, true) then
		reason = L.why_refused
	elseif string.find(why, "theme file was not placed", 1, true) then
		reason = L.why_file
	elseif string.find(why, "line was not added", 1, true) then
		reason = L.why_line
	elseif string.find(why, "cannot be read", 1, true) then
		reason = L.why_record
	end
	return string.format(L.not_made, name, reason)
end

-- The lines after "Turn the look on": each change the last ask did not make, then each setting the
-- record's wait gave up on, one line per change.
local function turn_lines(state, look)
	local out, seen = {}, {}
	for _, line in ipairs(state.said_apply or {}) do
		table.insert(out, line.text)
		seen[line.id] = true
	end
	local status = state.facts and type(state.facts.status) == "table" and state.facts.status or {}
	local wait = type(status.wait) == "table" and status.wait or {}
	if look == "gave_up" then
		local why = type(wait.why) == "table" and wait.why or {}
		for _, id in ipairs(type(wait.failed) == "table" and wait.failed or {}) do
			if not seen[id] then table.insert(out, not_made(id, why[id])) end
		end
		table.insert(out, L.try_again)
	end
	return out
end

local function setup_page(state)
	local f = state.facts
	local rows = {}
	local ready = f ~= nil
	if ready and f.record and type(f.plan) == "table" then
		local by_id = {}
		for _, change in ipairs(f.plan) do
			if type(change) == "table" and change.id ~= nil then by_id[tostring(change.id)] = change end
		end
		-- a row shows when the plan holds any of its changes (the font's only with the font here)
		for _, row in ipairs(ROWS) do
			local words = {}
			for _, k in ipairs(row.keys) do
				if by_id[k] then table.insert(words, change_words(by_id[k])) end
			end
			if #words > 0 then
				table.insert(rows, { id = "tick:" .. row.id, label = row.short,
					hint = row.walk .. " " .. table.concat(words, " "),
					control = { k = "switch", on = row_on(state, row) } })
			end
		end
	end
	if not state.doctor then
		table.insert(rows, { id = "font", label = L.name_font, hint = L.font_unknown })
	elseif state.doctor.font ~= true then
		-- the walk's no-font row, its switch off: there is no font change to make
		table.insert(rows, { id = "font", label = L.name_font, hint = L.font_none,
			disabled = L.font_none, control = { k = "switch", on = false } })
		table.insert(rows, { id = "font-page", label = L.name_font_page,
			control = { k = "action", act = "font-page", label = L.font_link } })
	end
	-- the light line, only while the theme row is on: only that row turns this Tern dark
	if ready and row_on(state, THEME_ROW) then
		if f.light then
			table.insert(rows, { id = "light", label = L.name_dark, hint = L.light })
		elseif f.maybe_light then
			table.insert(rows, { id = "light", label = L.name_dark, hint = L.maybe_light })
		end
	end
	if ready then
		local on_n = tonumber(f.others) or 0
		local all_n = math.max(tonumber(f.others_installed) or on_n, on_n)
		local words = L.others_none
		if on_n > 0 and on_n == all_n then
			words = string.format(L.others_some, on_n)
		elseif on_n > 0 then
			words = string.format(L.others_mixed, on_n, all_n - on_n)
		elseif all_n > 0 then
			words = string.format(L.others_off, all_n)
		end
		table.insert(rows, { id = "others", label = L.name_others, hint = words .. " " .. L.never_off })
	end
	-- the daily check's line: showing this page lists the check (see `lists` below)
	table.insert(rows, { id = "check-line", label = L.name_check, hint = L.check_line })
	local look = ready and look_state(f) or "off"
	local on = look == "on"
	local turn = { id = "turn-on", label = on and L.is_on or L.turn_on, hint = on and L.saved or nil,
		control = { k = "action", act = "turn-on", label = on and L.is_on or L.turn_on } }
	if not ready then
		turn.disabled = L.waiting
	elseif not f.record then
		turn.disabled = L.no_record
	elseif look == "waiting" then
		turn.hint = L.wait_theme
		turn.disabled = L.wait_theme
	end
	local sections = { { id = "changes", title = L.head_changes, rows = rows },
		{ id = "turn", rows = { turn } } }
	return sections, lines_after("turn", turn_lines(state, look))
end

-- The lines box on Live parts: what the lines add and where (the walk's lines box), the two
-- buttons, and the lines printed under them ("Show me the lines first", then what "Add them"
-- did). Returns (rows, printed lines).
local function lines_box(state)
	local f = state.facts
	local plan = f and type(f.live) == "table" and f.live or nil
	local rows, printed = {}, {}
	if not plan or not plan.found then
		-- the found row says the check has not run (or the facts have not come yet)
		plan = plan or { found = false, files = {} }
	end
	local files = {}
	for _, file in ipairs(type(plan.files) == "table" and plan.files or {}) do files[file.agent] = file end
	local function row(id, label, hint)
		table.insert(rows, { id = id, label = label, hint = hint })
	end
	-- with no Python the box claims nothing about Claude Code or Codex: the found row names
	-- Python, and the buttons are off with that reason
	if plan.found and plan.python and plan.claude_off and plan.codex_off then
		row("lines-none", L.name_lines_none, L.lines_none)
		row("lines-rings", L.name_lines_rings, L.lines_none_rings)
	elseif plan.found and plan.python then
		if files.claude then
			row("lines-claude", L.name_lines_claude, string.format(L.lines_adds, #files.claude.events,
				files.claude.shown))
		elseif plan.claude_off then
			row("lines-claude", L.name_lines_claude, L.lines_no_claude)
		end
		if files.codex then
			row("lines-codex", L.name_lines_codex, string.format(L.lines_adds, #files.codex.events,
				files.codex.shown))
		elseif plan.codex_off then
			row("lines-codex", L.name_lines_codex, L.lines_no_codex)
		end
		if files.claude and files.claude.status then
			row("lines-status", L.name_lines_status, L.lines_sets_status)
		elseif plan.claude and plan.status_line then
			row("lines-status", L.name_lines_status, L.lines_status_own)
		end
		row("lines-own", L.name_lines_own, L.lines_own)
		if plan.codex then row("lines-trust", L.name_lines_trust, L.lines_trust) end
		if plan.refused then row("lines-refused", L.name_lines_refused, L.lines_refused) end
	end
	-- the two buttons, off until the lines can be added
	local off = nil
	if not f then
		off = L.waiting
	elseif not plan.found then
		off = L.doctor_none
	elseif not plan.python then
		off = L.needs_python
	elseif not plan.claude and not plan.codex then
		off = (plan.claude_off and plan.codex_off) and L.needs_agent or L.needs_agent_unknown
	elseif plan.refused then
		off = L.lines_refused
	elseif not f.record then
		off = L.no_record
	end
	-- "Added" on the add row only while every line the plugin added is in place
	local in_place = f and type(f.status) == "table" and f.status.lines_all == true
	local add = { id = "lines-add", label = L.add, hint = in_place and L.added or nil,
		control = { k = "action", act = "lines-add", label = L.add }, disabled = off }
	local show = { id = "lines-show", label = L.show,
		control = { k = "action", act = "lines-show", label = L.show }, disabled = off }
	table.insert(rows, add)
	table.insert(rows, show)
	if state.show_lines and not off then
		for _, agent in ipairs({ "claude", "codex" }) do
			local file = files[agent]
			if file then
				table.insert(printed, string.format(agent == "claude" and L.shown_claude or L.shown_codex,
					file.shown))
				table.insert(printed, table.concat(file.events, ", "))
			end
		end
		table.insert(printed, L.shown_script)
		if files.claude then table.insert(printed, string.format(L.shown_claude_runs, files.claude.command)) end
		if files.codex then table.insert(printed, string.format(L.shown_codex_runs, files.codex.command)) end
		if files.claude and files.claude.status then
			table.insert(printed, string.format(L.shown_status_runs, files.claude.status.command))
		end
	end
	for _, line in ipairs(state.said_lines or {}) do table.insert(printed, line) end
	return rows, printed
end

-- The lines after "Add them", from the window half's answer (see add_now). A file that refused
-- its lines is named, with one line saying why and what to do; "Add them" stays on, so a press
-- once the cause is gone adds them. A refusal with no known cause gets no why line.
local AGENT_NAMES = { claude = "Claude Code", codex = "Codex" }

local function cause_line(file)
	if type(file.cause) ~= "string" then return nil end
	if file.cause == "agent_folder" then
		local name = AGENT_NAMES[file.agent] or tostring(file.agent)
		return string.format(L.cause_agent_folder, name, tostring(file.folder), name, name)
	end
	return L["cause_" .. file.cause]
end

local function added_lines(r)
	if type(r) ~= "table" then return { string.format(L.apply_failed, "no answer came back.") } end
	if r.refused then return { L.lines_refused } end
	if r.record_unreadable then return { L.why_record, L.record_next } end
	local out, any_failed = {}, false
	for _, file in ipairs(type(r.files) == "table" and r.files or {}) do
		if file.ok ~= true then any_failed = true end
	end
	if not any_failed then return { L.added } end
	for _, file in ipairs(r.files) do
		if file.ok == true then
			table.insert(out, string.format(L.added_to, tostring(file.shown)))
		else
			table.insert(out, string.format(L.not_added, tostring(file.shown)))
			local because = cause_line(file)
			if because then table.insert(out, because) end
		end
	end
	return out
end

local function live_page(state)
	local d = state.doctor
	local found = { id = "found", label = L.name_found, hint = found_line(d) }
	if something_missing(d) then
		found.control = { k = "action", act = "check-again", label = L.check_again }
	end
	local live = { found }
	local vitals = {}
	local offer = offered(d)
	for _, o in ipairs(offer) do
		local row = { id = "row:" .. o.id, label = o.short, hint = o.label,
			control = { k = "switch", on = has_row(state.rows, o.name) ~= nil } }
		if o.hidden then
			row.hint = nil
			row.disabled = o.hidden
			row.control.on = false
		end
		table.insert(vitals, row)
	end
	for i, r in ipairs(state.rows) do
		-- a reading row draws no row of its own here, as Context and Week use draw none
		local known = r.kind == "reading"
		for _, o in ipairs(offer) do
			if o.name == r.name then known = true end
			for _, a in ipairs(o.also or {}) do
				if a.name == r.name then known = true end
			end
		end
		if not known then
			table.insert(vitals, { id = "own:" .. i, label = L.name_disk,
				hint = string.format(L.row_own, r.name), control = { k = "switch", on = true } })
		end
	end
	table.insert(vitals, { id = "add", label = L.row_add, hint = L.row_add_hint,
		control = { k = "text", value = "", placeholder = L.row_add } })
	local lines, printed = lines_box(state)
	local children = lines_after("lines", printed)
	for _, node in ipairs(lines_after("live", state.said_check and { state.said_check } or nil)) do
		table.insert(children, node)
	end
	return { { id = "live", title = L.head_live, rows = live },
		{ id = "lines", rows = lines },
		{ id = "vitals", title = L.head_vitals, rows = vitals } }, children
end

-- The daily check's module, for what the last answer said; nil when it did not load.
local okv, VERSION = pcall(require, "./version")
VERSION = okv and type(VERSION) == "table" and VERSION or nil

-- "7 Dec 2026 at 04:10", in this machine's own time
local function when(at)
	local text = os.date("%d %b %Y at %H:%M", at)
	return (string.gsub(text, "^0", ""))
end

local function check_rows(state)
	local rows = {}
	local okn, news = false, nil
	if VERSION then okn, news = pcall(VERSION.news) end
	news = okn and type(news) == "table" and news or {}
	if news.newer then
		table.insert(rows, { id = "latest", label = L.name_latest,
			hint = string.format(L.latest, news.newer, VERSION.UPDATE_LINE) })
	end
	table.insert(rows, { id = "check", label = L.name_check, hint = L.check,
		control = { k = "switch", on = state.check } })
	table.insert(rows, { id = "answer", label = L.name_answer,
		hint = news.at and string.format(L.answer_at, when(news.at)) or L.answer_none })
	return rows
end

local function updates_page(state)
	local sections = {}
	local line = newer_line(state.doctor, state.tested)
	if line then
		table.insert(sections, { id = "newer", title = L.head_newer,
			rows = { { id = "newer", label = L.name_newer, hint = line } } })
	end
	table.insert(sections, { id = "check", title = L.head_check, rows = check_rows(state) })
	local f = state.facts
	local back = { id = "put-back", label = L.back, control = { k = "action", act = "put-back", label = L.back } }
	if not f then
		back.disabled = L.waiting
	elseif not f.record then
		back.disabled = L.no_record
	end
	table.insert(sections, { id = "back", title = L.head_back, rows = { back } })
	table.insert(sections, { id = "remove", rows = {
		{ id = "remove", label = L.name_remove, hint = L.remove .. " " .. REMOVE_LINE },
		{ id = "removed-before", label = L.name_removed, hint = L.removed_before .. " " .. L.removed_fix },
	} })
	return sections, lines_after("back", state.said_back)
end

local PAGES = {
	{ id = "setup", label = "Setup", icon = "sliders" },
	{ id = "live", label = "Live parts", icon = "sparkle" },
	{ id = "updates", label = "Updates and the way back", icon = "refresh" },
}

local function view(state)
	local sections, children, lead
	if state.page == "live" then
		sections, children = live_page(state)
		lead = L.lead_live
	elseif state.page == "updates" then
		sections, children = updates_page(state)
		lead = L.lead_updates
	else
		sections, children = setup_page(state)
		lead = L.lead_setup
	end
	return { main = ui.col({ ui.node("prefs", {
		key = "prefs", title = L.title, lead = lead, pages = PAGES, page = state.page,
		sections = sections, editing = state.editing,
	}, children or {}) }) }
end

-- The lines after "Put everything back", from what the record module gave.
local function back_lines(state, r)
	local out = {}
	if type(r) ~= "table" then return { string.format(L.apply_failed, "no answer came back.") } end
	if r.state == "no_record" or r.state == "unreadable" then
		-- no record and the look never turned on in this store: there is nothing to put back
		local parts = kv("parts")
		if r.state == "no_record" and not (type(parts) == "table" and parts.look == true) then
			return { L.back_nothing }
		end
		table.insert(out, r.state == "no_record" and L.back_missing or L.back_unreadable)
		table.insert(out, L.back_manual_head)
		-- the font settings only when the check found the font: without it the look never sets them
		local font_here = type(state.doctor) == "table" and state.doctor.font == true
		local font_key = {}
		for _, k in ipairs(ROWS[3].keys) do font_key[k] = true end
		for _, m in ipairs(type(r.manual) == "table" and r.manual or {}) do
			if type(m) == "table" and m.kind == "setting" and font_key[tostring(m.where)] and not font_here then
				-- left out: a font setting on a machine without the font
			elseif type(m) == "table" and m.kind == "setting" then
				table.insert(out, string.format(L.back_manual, tostring(m.where), plain(m.set)))
			elseif type(m) == "table" and m.kind == "theme_file" then
				table.insert(out, string.format(L.back_manual_file, plain(m.where)))
			end
		end
		return out
	end
	-- each line names only what the record module says it did
	local settings_back, file_back = {}, false
	for _, id in ipairs(type(r.restored) == "table" and r.restored or {}) do
		id = tostring(id)
		if id == "theme_file" then
			file_back = true
		elseif string.sub(id, 1, 5) ~= "line:" then
			table.insert(settings_back, id)
		end
	end
	local failed = type(r.failed) == "table" and r.failed or {}
	local settings_failed = 0
	for _, id in ipairs(failed) do
		id = tostring(id)
		if id ~= "theme_file" and string.sub(id, 1, 5) ~= "line:" then settings_failed = settings_failed + 1 end
	end
	if #settings_back > 0 and settings_failed == 0 then
		table.insert(out, L.back_settings)
	elseif #settings_back > 0 then
		table.insert(out, string.format(L.back_settings_some, table.concat(settings_back, ", ")))
	end
	-- the live lines, per file: "out" only when no line failed; a file whose lines could not be
	-- taken out is named
	local home = home_dir()
	local where = type(r.where) == "table" and r.where or {}
	local line_failed, failed_files, seen_failed = false, {}, {}
	for _, id in ipairs(failed) do
		id = tostring(id)
		if string.sub(id, 1, 5) == "line:" then
			line_failed = true
			local path = where[id] or string.match(id, "^line:[^:]*:(.+)$") or "?"
			if not seen_failed[path] then
				seen_failed[path] = true
				table.insert(failed_files, path)
			end
		end
	end
	if r.live == "never_set_up" then
		table.insert(out, L.back_lines_none)
	elseif not line_failed then
		table.insert(out, L.back_lines_out)
	else
		local seen_out = {}
		for _, id in ipairs(type(r.restored) == "table" and r.restored or {}) do
			local path = string.match(tostring(id), "^line:[^:]*:(.+)$")
			if path and not seen_failed[path] and not seen_out[path] then
				seen_out[path] = true
				table.insert(out, string.format(L.back_lines_out_of, shown_path(path, home)))
			end
		end
	end
	if file_back then table.insert(out, L.back_theme) end
	table.insert(out, L.back_calls)
	for _, id in ipairs(failed) do
		id = tostring(id)
		if string.sub(id, 1, 5) ~= "line:" then
			local why = id == "theme_file" and L.back_why_file or L.back_why_setting
			table.insert(out, string.format(L.back_not, change_name(id), why))
		end
	end
	for _, path in ipairs(failed_files) do
		table.insert(out, string.format(L.back_not_lines, shown_path(path, home)))
	end
	for _, left in ipairs(type(r.left) == "table" and r.left or {}) do
		if type(left) == "table" and left.kind == "theme_file" then
			table.insert(out, string.format(L.back_hand_file, plain(left.where)))
		elseif type(left) == "table" and left.kind == "status_line" then
			table.insert(out, string.format(L.back_hand_status, shown_path(tostring(left.where), home)))
		elseif type(left) == "table" and left.kind == "line" then
			table.insert(out, string.format(L.back_hand_line, tostring(left.event),
				shown_path(tostring(left.where), home)))
		elseif type(left) == "table" then
			local what = left.kind == "setting" and left.where or left.label or left.id
			table.insert(out, string.format(L.back_hand, tostring(what), plain(left.now)))
		end
	end
	if #failed > 0 then table.insert(out, L.back_try_again) end
	table.insert(out, r.private_kept == true and L.back_left_private or L.back_left)
	table.insert(out, string.format(L.back_folder, state.data))
	return out
end

-- Each change an ask did not make, { id, text }, in the page's own words (see not_made).
local function apply_lines(r)
	if type(r) ~= "table" then
		return { { id = "apply", text = string.format(L.apply_failed, "no answer came back.") } }
	end
	local out = {}
	local why = type(r.why) == "table" and r.why or {}
	local failed = type(r.failed) == "table" and r.failed or {}
	local file_failed = false
	for _, id in ipairs(failed) do
		if tostring(id) == "theme_file" then file_failed = true end
	end
	for _, id in ipairs(failed) do
		table.insert(out, { id = id, text = not_made(id, why[id], file_failed) })
	end
	-- the step after a change not made; with a wait still running, its own end gives the step.
	-- With the saved record unreadable, pressing again fails the same way every time, so the
	-- step named is the one that works: the way back's list of values to change by hand.
	local pending = type(r.pending) == "table" and r.pending or {}
	local unreadable = false
	for _, id in ipairs(failed) do
		local w = why[id]
		if type(w) == "string" and string.find(w, "cannot be read", 1, true) then unreadable = true end
	end
	if #failed > 0 and #pending == 0 then
		table.insert(out, { id = "try_again", text = unreadable and L.record_next or L.try_again })
	end
	return out
end

-- Any choice the person makes on the page ("Turn the look on", "Add them", a tick, a switch, a
-- row, "Check again") sets the plugin up first, so its own write is kept (record.set_up_now).
local function set_up_now(state)
	local okr, rec = pcall(require, "./record")
	if okr and type(rec) == "table" and rec.set_up_now then
		rec.set_up_now({ doctor = kept_doctor(), listed = state.listed == true })
	end
end

-- The daily check makes no request until a page has shown its line: Setup (the page setup opens
-- on, which every person opens to turn the look on) and Updates both show it. Seeing a page is no
-- choice, so it is kept in the page's memory and written at the person's first choice
-- (set_up_now), and at once while the plugin is set up (the store's own gate keeps it out
-- otherwise).
local function show_listing(state)
	if state.page ~= "setup" and state.page ~= "updates" then return end
	state.listed = true
	if kv("check_listed") ~= true then keep("check_listed", true) end
end

-- The page asks the window half to act: the ask file, then an open the window half claims. The
-- ask carries the machine check's answer the host half keeps, so the window half has it with no
-- doctor.json.
local function ask(state, cx, verb)
	if not state.facts then return end
	if verb == "apply" or verb == "lines" then set_up_now(state) end
	state.asks = (state.asks or 0) + 1
	local body = tern.json.encode({ verb = verb, n = state.asks, choice = choice_of(state),
		doctor = kept_doctor() })
	local ok = pcall(tern.fs.write, state.data .. "/" .. ASK, body .. "\n")
	if ok then pcall(function() cx:open(state.data .. "/" .. ASK) end) end
end

-- "Check again": the host half's machine check (ctx.check_machine, which answers at once: true
-- when it starts a check, false when one is already running), then the check's answer read every
-- CHECK_LOOK_MS until it changes, CHECK_LOOKS looks at most (the check's own runs are cut at
-- 20 s, and the no-Python report's Tern run at 5 s). Once it changes, or the looks run out, the
-- page reads its files again and asks the window half for new facts, so the lines box follows.
local CHECK_LOOK_MS = 500
local CHECK_LOOKS = 70

-- The check's answer now: the host half's memory (each check's answer, as printed), else
-- doctor.json.
local function doctor_text(state)
	if kept_doctor() then return kept_doctor() end
	local ok, raw = pcall(tern.fs.read, state.data .. "/doctor.json", 65536)
	return ok and raw or nil
end

local function check_again(state, cx)
	set_up_now(state) -- the person's own choice
	local run = HOST_CTX and HOST_CTX.check_machine
	if type(run) ~= "function" then
		state.said_check = L.check_none
		return
	end
	local was = doctor_text(state)
	local okr, started = pcall(run)
	if not okr then
		state.said_check = L.check_none
		return
	end
	state.said_check = started and L.checking or L.check_busy
	state.check_seq = (state.check_seq or 0) + 1
	local seq = state.check_seq
	-- Each look also asks the host half whether the check is still running: a check that ended
	-- with the answer's text unchanged found nothing new (the same machine prints the same
	-- bytes), and one still running when the looks run out is named as such.
	local running = HOST_CTX and HOST_CTX.check_running
	local function still_running()
		if type(running) ~= "function" then return nil end
		local okc, on = pcall(running)
		if not okc then return nil end
		return on == true
	end
	local function look(n)
		pcall(tern.timer, CHECK_LOOK_MS, function()
			if seq ~= state.check_seq then return end
			local same = doctor_text(state) == was
			local on = still_running()
			if same and on ~= false and n > 1 then return look(n - 1) end
			read_files(state)
			if not same then
				state.said_check = nil
			elseif on == false then
				state.said_check = L.check_nothing_new
			elseif on == true then
				state.said_check = L.check_still
			else
				state.said_check = nil
			end
			pcall(cx.render, cx)
			ask(state, cx, "facts")
		end)
	end
	look(CHECK_LOOKS)
end

local function on_facts(state, value, cx)
	local ok, f = pcall(tern.json.decode, type(value) == "string" and value or "")
	if not ok or type(f) ~= "table" then return end
	state.facts = f
	read_files(state)
	-- The window half pushes facts on its own (at its start, a focus, a page drawn), before it
	-- has the machine check's answer when no doctor.json is there. Facts whose lines box found no
	-- report, while this half holds one, get one "facts" ask per report, which carries it over.
	local n = HOST_CTX and tonumber(HOST_CTX.doctor_n) or nil
	if n and kept_doctor() and type(f.live) == "table" and f.live.found == false
		and state.doctor_sent ~= n then
		state.doctor_sent = n
		ask(state, cx, "facts")
	end
	if f.verb == "apply" then
		state.said_apply = apply_lines(f.result)
		if type(f.result) == "table" and f.result.ok then
			state.parts.look = true
			local parts = kv("parts")
			parts = type(parts) == "table" and parts or {}
			parts.look = true
			keep("parts", parts)
		end
	elseif f.verb == "lines" then
		state.said_lines = added_lines(f.result)
	elseif f.verb == "back" then
		state.said_back = back_lines(state, f.result)
		state.said_apply = nil
		state.said_lines = nil
		if type(f.result) == "table" and f.result.state == "back" then
			state.parts.look = false
			-- a whole way back emptied the data folder, the store with it: no `parts` already reads
			-- the look as off, and nothing is written there until the plugin is set up again
			if f.result.emptied then
				state.parts = stored_parts() -- the page shows what the empty store holds
			else
				local parts = kv("parts")
				parts = type(parts) == "table" and parts or {}
				parts.look = false
				keep("parts", parts)
			end
			-- the way back set the vitals to none picked in the store: the page's rows follow
			state.rows = stored_rows()
		end
	end
end

local function set_row(state, offer_id, on)
	state.rows = stored_rows() -- the store may hold rows the row action added since the page read it
	for _, o in ipairs(offered(state.doctor)) do
		if o.id == offer_id and not o.hidden then
			local each = { { name = o.name, kind = o.kind, path = o.path } }
			for _, a in ipairs(o.also or {}) do table.insert(each, a) end
			for _, r in ipairs(each) do
				local at = has_row(state.rows, r.name)
				if on and not at then
					table.insert(state.rows, { name = r.name, kind = r.kind, path = r.path })
				elseif not on and at then
					table.remove(state.rows, at)
				end
			end
			keep_rows(state.rows)
		end
	end
end

local function add_own(state, path)
	set_up_now(state) -- the person's own choice
	state.rows = stored_rows() -- the store may hold rows the row action added since the page read it
	path = string.gsub(path or "", "^%s+", "")
	path = string.gsub(path, "%s+$", "")
	if path == "" or #path > 120 or has_row(state.rows, path) then return end
	local share = string.sub(path, 1, 2) == "\\\\" or string.sub(path, 1, 2) == "//"
	table.insert(state.rows, { name = path, kind = share and "share" or "disk", path = path })
	keep_rows(state.rows)
end

local function event(state, ev, cx)
	if ev.ev == "change" and type(ev.item) == "string" then
		set_up_now(state) -- the person's own choice
		local kind, id = string.match(ev.item, "^(%a+):(.+)$")
		local on = ev.value == true
		if kind == "tick" then
			for _, row in ipairs(ROWS) do
				if row.id == id then
					for _, k in ipairs(row.keys) do state.changes[k] = on end
					keep("changes", state.changes)
				end
			end
		elseif kind == "row" then
			set_row(state, id, on)
		elseif kind == "own" and not on then
			local i = tonumber(id)
			local name = i and state.rows[i] and state.rows[i].name
			-- the store may hold rows the row action added since the page read it
			state.rows = stored_rows()
			local at = name and has_row(state.rows, name)
			if at then
				table.remove(state.rows, at)
				keep_rows(state.rows)
			end
		elseif ev.item == "check" then
			state.check = on
			keep("check", on)
		end
	elseif ev.ev == "activate" and ev.item == "add" then
		state.editing = { row = "add", draft = "", cursor = 0 }
	elseif ev.ev == "action" then
		if ev.act == "page" and (ev.value == "setup" or ev.value == "live" or ev.value == "updates") then
			state.page = ev.value
			state.editing = nil
			show_listing(state)
			-- what "Add them" said belongs to that click; the add row's own hint stays
			state.said_lines = nil
		elseif ev.act == "check-again" then
			check_again(state, cx)
		elseif ev.act == "lines-add" then
			ask(state, cx, "lines")
		elseif ev.act == "lines-show" then
			state.show_lines = true
		elseif ev.act == "facts" then
			on_facts(state, ev.value, cx)
		elseif ev.act == "turn-on" then
			local look = state.facts and look_state(state.facts) or "off"
			if look ~= "on" and look ~= "waiting" then
				ask(state, cx, "apply")
			end
		elseif ev.act == "put-back" then
			ask(state, cx, "back")
		elseif ev.act == "font-page" then
			pcall(function() cx:open(FONT_PAGE) end)
		elseif ev.act == "close" then
			state.editing = nil
		end
	end
end

local function key(state, k, _cx)
	local e = state.editing
	if not e then return false end
	if k.name == "escape" then
		state.editing = nil
	elseif k.name == "enter" then
		add_own(state, e.draft)
		state.editing = nil
	elseif k.name == "backspace" then
		e.draft = string.sub(e.draft, 1, math.max(0, #e.draft - 1))
	elseif k.name == "paste" or (type(k.text) == "string" and k.text ~= "" and not k.ctrl and not k.meta) then
		local text = string.gsub(k.text or "", "[%c]", "")
		e.draft = string.sub(e.draft .. text, 1, 120)
	else
		return false
	end
	if state.editing then state.editing.cursor = #state.editing.draft end
	return true
end

function M.host(ctx)
	HOST_CTX = ctx
	local data = (ctx and ctx.data) or tern.plugin.data
	tern.block.define("setup", {
		font = "sans",
		init = function(_cx, _args, saved)
			local state = { data = data, page = "setup", parts = stored_parts(),
				changes = stored_changes(), rows = stored_rows(), check = kv("check") ~= false }
			if type(saved) == "table" and (saved.page == "live" or saved.page == "updates") then
				state.page = saved.page
			end
			show_listing(state)
			read_files(state)
			return state
		end,
		view = function(state) return view(state) end,
		title = function(_state) return "AI Event Rings setup" end,
		event = event,
		key = key,
		save = function(state) return { page = state.page } end,
	})
end

-- ------------------------------------------------------------------ window half: the facts

local W = { data = nil, record = nil, log = {} }

local function wlog(text)
	table.insert(W.log, os.date("!%Y-%m-%dT%H:%M:%SZ") .. " " .. text)
	if #W.log > 100 then table.remove(W.log, 1) end
	pcall(tern.fs.write, W.data .. "/setup-log.txt", table.concat(W.log, "\n") .. "\n")
end

local function setup_panes(cx)
	local out = {}
	local ok, list = pcall(function() return cx.session:panes() end)
	if ok and type(list) == "table" then
		for _, p in ipairs(list) do
			if type(p) == "table" and p.block == KIND then table.insert(out, p.pane) end
		end
	end
	return out
end

-- Other plugins in the plugins folder: how many are on (not turned off), and how many are
-- installed.
local function others(cx)
	local dir = string.match(tern.plugin.dir, "^(.*)[/\\][^/\\]+[/\\]?$")
	if not dir then return 0, 0 end
	local ok, names = pcall(tern.fs.list, dir)
	if not ok or type(names) ~= "table" then return 0, 0 end
	local off = {}
	local okd, disabled = pcall(function() return cx.settings:get("plugins_disabled") end)
	if okd and type(disabled) == "table" then
		for _, id in ipairs(disabled) do off[id] = true end
	end
	local on_n, all_n = 0, 0
	for _, name in ipairs(names) do
		if name ~= tern.plugin.id and string.sub(name, 1, 1) ~= "."
			and tern.fs.exists(dir .. "/" .. name .. "/plugin.toml") then
			all_n = all_n + 1
			if not off[name] then on_n = on_n + 1 end
		end
	end
	return on_n, all_n
end

local function all_ticked(font)
	local changes = {}
	for _, row in ipairs(ROWS) do
		for _, k in ipairs(row.keys) do changes[k] = true end
	end
	return { changes = changes, font = font }
end

-- "Add them": the plugin's lines into each file the plan names, through the record module, so
-- the saved record keeps them for "Put everything back". The look's own changes are all left
-- out of this ask. The answer, for the page:
--   { ok, refused?, record_unreadable?, files = { { agent, shown, folder, ok, cause? } } }
-- where cause is record.apply's for the file (one of record.luau add_lines' causes).
local function add_now(cx, doctor)
	local plan = live_plan(doctor)
	if not plan.python or not (plan.claude or plan.codex) or plan.refused or #plan.files == 0 then
		return { ok = false, refused = plan.refused == true, files = tern.json.array() }
	end
	local none = {}
	for _, row in ipairs(ROWS) do
		for _, k in ipairs(row.keys) do none[k] = false end
	end
	local lines, status_line = {}, nil
	for _, file in ipairs(plan.files) do
		for _, event in ipairs(file.events) do
			table.insert(lines, { path = file.path, event = event, entry = group_text(event, file.command),
				keep_dir = file.keep_dir == true })
		end
		if file.status then
			status_line = { path = file.path, entry = file.status.entry, keep_dir = file.keep_dir == true }
		end
	end
	local ok, r = pcall(W.record.apply, cx, { changes = none, font = false, lines = lines,
		status_line = status_line })
	if not ok then
		wlog("record.apply for the lines: " .. tostring(r))
		r = { ok = false, failed = {}, why = {} }
	end
	local failed = type(r.failed) == "table" and r.failed or {}
	local why = type(r.why) == "table" and r.why or {}
	local causes = type(r.cause) == "table" and r.cause or {}
	local out = { ok = ok and r.ok == true, files = {} }
	for _, file in ipairs(plan.files) do
		local file_ok, cause = ok, nil
		for _, id in ipairs(failed) do
			local w = why[id]
			if string.match(tostring(id), "^line:[^:]*:(.+)$") == file.path then
				file_ok = false
				cause = cause or causes[id]
				if type(w) == "string" and string.find(w, "cannot be read", 1, true)
					and string.find(w, "saved record", 1, true) then
					out.record_unreadable = true
				end
			end
		end
		table.insert(out.files, { agent = file.agent, shown = file.shown, folder = file.folder,
			ok = file_ok, cause = cause })
	end
	wlog("lines added: " .. tostring(out.ok))
	return out
end

-- The machine check's answer: doctor.json, else the last one a page's ask carried over from the
-- host half's memory (W.doctor, its text), so with nothing set up the lines box still knows what
-- was found and "Add them" stays on.
W.doctor = nil
local function doctor_now()
	local d = read_json(W.data .. "/doctor.json")
	if d == nil and W.doctor then
		local ok, kept = pcall(tern.json.decode, W.doctor)
		if ok and type(kept) == "table" then d = kept end
	end
	return d
end

local function gather(cx)
	local f = { os = system(), record = W.record ~= nil }
	local doctor_here = doctor_now()
	local okl, live = pcall(live_plan, doctor_here)
	if okl then
		f.live = live
	else
		wlog("live_plan: " .. tostring(live))
	end
	local okt, theme = pcall(function() return cx.settings:get("theme") end)
	f.theme = okt and type(theme) == "string" and theme or nil
	local mode = f.theme and string.lower(f.theme) or nil
	f.light = mode == "light"
	-- Tern's plugin types (0.9.40) give no reading of the computer's own light or dark setting,
	-- so a Tern that follows it may be drawing light now.
	f.maybe_light = mode == "system"
	local oko, on_n, all_n = pcall(others, cx)
	f.others = oko and on_n or 0
	f.others_installed = oko and all_n or 0
	if W.record then
		local doctor = doctor_here
		local font = doctor ~= nil and doctor.font == true
		local okp, plan = pcall(W.record.plan, cx, all_ticked(font))
		if okp and type(plan) == "table" then f.plan = plan else wlog("record.plan: " .. tostring(plan)) end
		local oks, status = pcall(W.record.status, cx)
		if oks and type(status) == "table" then f.status = status else wlog("record.status: " .. tostring(status)) end
	end
	return f
end

-- Panes this window half has handed facts to, since each one's block last started.
W.fed = {}

local function push(cx, f)
	local text = tern.json.encode(f)
	local panes = setup_panes(cx)
	for _, pane in ipairs(panes) do
		local ok, err = pcall(function()
			cx.session:event(pane, { ev = "action", id = "main.prefs", act = "facts", value = text })
		end)
		if ok then W.fed[pane] = true end
		if not ok then wlog("facts to pane " .. tostring(pane) .. " failed: " .. tostring(err)) end
	end
	return #panes
end

-- Whether a setup pane's block is drawn now. An ended block (Tern's card over it, as after the
-- plugin was removed) has no surface left to read; a page Tern draws again, by the card's
-- Restart or in a tab Tern brings back, has one again, with no facts yet.
local function drawn(cx, pane)
	local ok, tree = pcall(function()
		return cx.session:surface(pane, { as = "text", depth = 0, nodes = 1, max_chars = 64 })
	end)
	return ok and tree ~= nil
end

-- Once a second, a setup page drawn and not yet handed facts since its block started gets them,
-- so its buttons never stay off. An ended pane is forgotten, so its Restart counts as a start.
local SEEK_MS = 1000
local function seek()
	tern.timer(SEEK_MS, function(cx)
		if cx then
			local ok, err = pcall(function()
				local want = false
				for _, pane in ipairs(setup_panes(cx)) do
					if not drawn(cx, pane) then
						W.fed[pane] = nil
					elseif not W.fed[pane] then
						want = true
					end
				end
				if want then
					local n = push(cx, gather(cx))
					wlog("a setup page drawn without facts: facts to " .. tostring(n) .. " setup panes")
				end
			end)
			if not ok then wlog("seek failed: " .. tostring(err)) end
		end
		seek()
	end)
end

local function push_later(ms, why)
	tern.timer(ms, function(cx)
		if not cx then
			wlog(why .. ": no window cx")
			return
		end
		local ok, n = pcall(function() return push(cx, gather(cx)) end)
		wlog(why .. ": facts to " .. tostring(ok and n or ("none: " .. tostring(n))) .. " setup panes")
	end)
end

-- While the record waits for Tern to list the theme, read its status on a short timer, and hand the
-- page new facts once the wait ends (set or gave up), so the page says so without a click. It
-- runs for as long as the record's wait reads `waiting`, never a fixed count: the record ends
-- every wait itself, and one left by a closed Tern is ended when the window half starts. A newer
-- watch ends an older one. Each tick reads only record.json.
local WATCH_MS = 400
local watch_seq = 0

local function waiting(cx)
	local ok, status = pcall(W.record.status, cx)
	return ok and type(status) == "table" and type(status.wait) == "table"
		and status.wait.state == "waiting"
end

local function watch_tick(seq, tick)
	tern.timer(WATCH_MS, function(cx)
		if seq ~= watch_seq or not cx or not W.record then return end
		if waiting(cx) then
			watch_tick(seq, tick + 1)
			return
		end
		local ok, n = pcall(function() return push(cx, gather(cx)) end)
		wlog("wait ended after " .. tick .. " ticks: facts to " .. tostring(ok and n or ("none: " .. tostring(n)))
			.. " setup panes")
	end)
end

local function watch_wait()
	watch_seq = watch_seq + 1
	watch_tick(watch_seq, 1)
end

-- The new facts with an ask's answer, to every setup page.
local function answered(cx, verb, result)
	local f = gather(cx)
	f.verb, f.result = verb, result
	push(cx, f)
	wlog("answered " .. tostring(verb))
	if verb == "apply" and waiting(cx) then watch_wait() end
end

-- An ask from the page: run the record module's function, then the new facts with its answer.
-- "Put everything back" runs at once, from the click's own event, with any number of windows.
-- An ask carries the machine check's answer the host half keeps (W.doctor).
local function answer(cx)
	local body = read_json(W.data .. "/" .. ASK)
	pcall(tern.fs.remove, W.data .. "/" .. ASK)
	if type(body) ~= "table" then return end
	if type(body.doctor) == "string" and body.doctor ~= "" then W.doctor = body.doctor end
	local result = nil
	if W.record and body.verb == "apply" then
		local ok, r = pcall(W.record.apply, cx, body.choice)
		result = ok and r or { ok = false, failed = { "apply" }, why = { apply = tostring(r) } }
	elseif W.record and body.verb == "lines" then
		local ok, r = pcall(add_now, cx, doctor_now())
		result = ok and r or nil
		if not ok then wlog("lines: " .. tostring(r)) end
	elseif W.record and body.verb == "back" then
		local ok, r = pcall(W.record.back, cx)
		result = ok and r or nil
		if not ok then wlog("record.back: " .. tostring(r)) end
	end
	answered(cx, body.verb, result)
end

local function is_ask(path)
	return type(path) == "string" and string.find(path, ASK, 1, true) ~= nil
		and string.find(path, tern.plugin.id, 1, true) ~= nil
end

local function claim()
	tern.timer(0, function(cx)
		if cx then
			local ok, err = pcall(answer, cx)
			if not ok then wlog("answer failed: " .. tostring(err)) end
		end
	end)
	return { handled = true }
end

-- The row action: the hidden command `add-rows`, run through Tern's control channel by a program
-- of the person's own (`tern ctl plugins run plugin.ai-event-rings.add-rows`). The channel passes
-- no arguments, so it reads `rows-ask.json` in the data folder:
--   { "format": 1, "rows": [ { "name": "<the row's label>", "path": "<its readings.json entry>" } ] }
-- and removes it. Each entry becomes a reading row { name, kind = "reading", path } in the store,
-- unless a row of that name is there already, so the same ask run twice adds nothing. A name or a
-- path that is empty or over ROW_MAX characters, or an entry that is not a name and a path, is
-- left out, and the log names it by its place in the list. While the plugin is not set up it adds
-- nothing (record.luau's gate would refuse the write), and the log says so. One log line a run.
local ROWS_ASK = "rows-ask.json"
local ROW_MAX = 120

local function ask_fault(e)
	if type(e) ~= "table" or type(e.name) ~= "string" or type(e.path) ~= "string" then
		return "not a name and a path"
	end
	if string.match(e.name, "^%s*$") or string.match(e.path, "^%s*$") then
		return "an empty name or path"
	end
	if #e.name > ROW_MAX or #e.path > ROW_MAX then
		return "a name or path longer than " .. ROW_MAX .. " characters"
	end
	return nil
end

local function add_rows()
	local file = W.data .. "/" .. ROWS_ASK
	if not tern.fs.exists(file) then
		wlog("add-rows: no " .. ROWS_ASK .. ", nothing added")
		return
	end
	local req = read_json(file, 65536)
	pcall(tern.fs.remove, file)
	local okr, rec = pcall(require, "./record")
	if not (okr and type(rec) == "table" and rec.set_up and rec.set_up()) then
		wlog("add-rows: the plugin is not set up yet, so nothing added")
		return
	end
	if not req or req.format ~= 1 or type(req.rows) ~= "table" then
		wlog("add-rows: " .. ROWS_ASK .. " is not { format 1, rows }, so nothing added")
		return
	end
	local rows = stored_rows()
	local added, left = 0, {}
	for i, e in ipairs(req.rows) do
		local fault = ask_fault(e)
		if fault then
			table.insert(left, "entry " .. i .. " (" .. fault .. ")")
		elseif not has_row(rows, e.name) then
			table.insert(rows, { name = e.name, kind = "reading", path = e.path })
			added = added + 1
		end
	end
	if added > 0 then keep_rows(rows) end
	wlog("add-rows: added " .. added .. " of " .. #req.rows
		.. (#left > 0 and ("; left out " .. table.concat(left, ", ")) or ""))
end

function M.window(ctx)
	W.data = (ctx and ctx.data) or tern.plugin.data
	tern.command({ id = "add-rows", title = "Add reading rows",
		available = function(_cx) return false end,
		run = function(_cx)
			local ok, err = pcall(add_rows)
			if not ok then wlog("add-rows failed: " .. tostring(err)) end
		end })
	W.record = ctx and ctx.record or nil
	tern.route.open(function(req, _cx)
		if is_ask(req and req.path) then return claim() end
		return nil
	end)
	tern.route.link(function(link, _cx)
		if is_ask(link and link.url) then return claim() end
		return nil
	end)
	tern.on("window_start", function(cx)
		pcall(function() push(cx, gather(cx)) end)
		push_later(1500, "window_start")
		-- a wait still running at start (a second window, say) is watched like a new one
		if W.record and waiting(cx) then watch_wait() end
	end)
	tern.on("pane_created", function(_ev, _cx)
		push_later(300, "pane_created")
	end)
	-- a setup tab coming to the front gets the facts as they are now
	tern.on("focus", function(ev, cx)
		local ok, p = pcall(function() return cx.session:pane(ev.pane) end)
		if ok and type(p) == "table" and p.block == KIND then push_later(50, "focus") end
	end)
	seek()
	-- The test command for the live lines' text: registered only while the marker file
	-- `setup-test-mode` sits in the data folder (only a test writes it), hidden from the command
	-- list. It reads `setup-test-in.json` ({ n, cases = { { system, python, dir, codex } } }) and
	-- writes `setup-test-out.json` ({ n, results = { { command, why, group, status } } }), where
	-- group is the Notification event's group for that command and status the status line's
	-- command for the same case.
	if tern.fs.exists(W.data .. "/setup-test-mode") then
		tern.command({ id = "setup-test", title = "Setup test", icon = "puzzle",
			available = function(_cx) return false end,
			run = function(_cx)
				local out = { n = nil, results = {} }
				local ok, err = pcall(function()
					local req = read_json(W.data .. "/setup-test-in.json") or {}
					out.n = req.n
					for _, c in ipairs(type(req.cases) == "table" and req.cases or {}) do
						local command, why = line_command(c.system, c.python, c.dir, c.codex == true)
						table.insert(out.results, { command = command, why = why,
							group = command and group_text("Notification", command) or nil,
							status = line_command(c.system, c.python, c.dir, false, "status_line.py") })
					end
				end)
				if not ok then out.err = tostring(err) end
				pcall(tern.fs.write, W.data .. "/setup-test-out.json", tern.json.encode(out, true) .. "\n")
			end })
	end
	wlog("window ready, record " .. tostring(W.record ~= nil))
end

return M
