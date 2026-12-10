-- record.luau: the saved record and "Put everything back".
--
-- Which half each function runs in:
--   record.plan(cx, choice)   the window half
--   record.apply(cx, choice)  the window half
--   record.back(cx)           the window half
--   record.status(cx)         the window half (it reads only record.json, so it also works in the
--                             host half, with any cx or none)
-- Tern's settings call (cx.settings: list, set_many, describe) and cx:command("reload_config")
-- were tried and work in a window command's cx; a host block's cx was never tried for them. So
-- the setup page hands each call to its window half. tern.fs works in both halves.
-- The test command `record-test` is registered by M.window(ctx), in the window half, only while
-- the file `record-test-mode` sits in the plugin's data folder. It is hidden from the command
-- list (`available` answers false); it reads `record-test-in.json` and writes
-- `record-test-out.json`, both in the data folder.
--
-- One shape serves every change: { id, kind, where, before, set, label }.
--   kind "setting"     where = the settings key (id = the key)
--   kind "theme_file"  where = the theme file's path in Tern's themes folder (id = "theme_file")
--   kind "line"        where = a Claude Code or Codex settings file (id = "line:<event>:<path>"),
--                      set = the plugin's entry, one line of JSON text, added last in hooks.<event>;
--                      in the record also event, placed (true once the line is in the file),
--                      and list_was, hooks_was, file_was ("missing" when that list, the `hooks`
--                      object or the file itself was not there before, so the way back takes
--                      out only what the plugin made), and dir_was ("missing" when the file's
--                      folder was not there either: the add makes it, the way back takes it out
--                      once it is empty)
--   kind "status_line" where = Claude Code's settings file (id = "line:statusLine:<path>"),
--                      set = the plugin's status line, one line of JSON text, as the file's
--                      top-level statusLine; planned only while the file holds no status line of
--                      the person's own, and taken out only while its text is still the plugin's
--                      (a status line set since is left alone and named in `left`)
-- `before` is the value now, or the text "was not set".
-- A record that holds only live lines (added from the live parts page) does not count as the
-- look being on; `status` says so in `on`, and whether the lines are in place in `lines`.
--
-- choice = { changes = { [key or "theme_file"] = true | false }, font = true | false,
--            lines = { { path, event, entry, keep_dir }, ... } (optional),
--            status_line = { path, entry, keep_dir } (optional) }
-- keep_dir (optional) is true when the file's folder must not be made if it is missing: the add
-- then refuses that file with the cause "agent_folder" (see add_lines).
-- A change the choice does not name counts as ticked. The font keys are planned only when
-- `font` is true. The theme file goes with the "theme_file" tick.
--
-- record.json, in the data folder, is written before the first change and holds each change with
-- its value from before. Its `state` is "applying" (written, changes under way), "on" (every
-- change made) or "back" (put back). The value from before is read from Tern's own settings
-- list, never from settings.json: Tern leaves a key at its default out of that file.
--
-- "Put everything back" works from what is there now, so it can run any number of times and
-- after a stop at any point:
--   a value that still holds what the plugin set     goes back to its value from before
--   a value that already holds its value from before  counts as back, nothing is written
--   any other value (changed by hand after)            is left alone and named in `left`
-- A key that was not set goes back with tern.json.null; `theme` refuses null and goes back by
-- its default. Each value written is read back from Tern's own list after the write: one Tern
-- does not hold counts as failed ("Not put back"), never as back. The plugin's lines come out by
-- a splice of the file's own text, so every other byte stays. The record of ring events
-- (calls.jsonl, born.json, hues.json, readings.json) is emptied, and the vitals go back to none
-- picked (the store's `rows`), so no helper writes into the data folder until a row is picked. With no record, or one that cannot be read, nothing is changed and `manual` lists
-- every value the plugin sets.
--
-- This module never writes the store's keys `parts`, `changes`, `rows` or `check`, and shows no
-- words of its own but each change's `label`.
local tern = tern or require("tern")

local M = {}

-- ---------------------------------------------------------------- the set-up rule
--
-- The plugin is set up while the file set-up.json sits in the data folder. Only a person's choice
-- on the setup page writes it (M.set_up_now), before the choice's own write; "Put everything
-- back" removes it first when it empties the folder. A fresh install and a put-back plugin are the
-- same state, and neither writes a file until a choice. The test is the file itself, so it holds
-- in both halves, in every window and after a restart, with no signal between them.
-- One gate does it: this module, loaded in both halves, wraps Tern's tern.fs.write and
-- tern.kv.set once per half (Lua VM), so every module's write passes through it (wrapping was
-- measured to reach a sibling module's own `tern` on Tern 0.9.40, 7 Dec 2026):
--   before a write into the data folder, or any store write: no set-up.json, no write;
--   after it, the gate looks again: if set-up.json has gone (a way back ran meanwhile, in any
--   window), a file write removes its own file and a store write removes the store's kv.json.
-- Outside the rule: a test road's own files (a name holding "-test-"), set-up.json itself, and the
-- setup page's ask file (setup-ask.json), which the window half reads and removes at once. While
-- the test switch logs-test-mode is in the data folder, the logs (a name holding "-log.") are
-- written with nothing set up too, so a test can read a fresh install's logs.
local SET_UP = "set-up.json"
local LOGS_SWITCH = "logs-test-mode"
local ASK = "setup-ask.json"

local function norm(path)
	return string.lower((string.gsub(tostring(path or ""), "\\", "/")))
end

local function there(path)
	local ok, yes = pcall(tern.fs.exists, path)
	return ok and yes == true
end

-- Whether the plugin is set up: set-up.json is in the data folder.
local function set_up()
	return there(tern.plugin.data .. "/" .. SET_UP)
end
M.set_up = set_up

-- The file's name inside the data folder, or nil when the path is elsewhere.
local function name_in_data(path)
	local p, d = norm(path), norm(tern.plugin.data) .. "/"
	if string.sub(p, 1, #d) ~= d then return nil end
	return string.sub(p, #d + 1)
end

local function outside_rule(name)
	if string.find(name, "-test-", 1, true) or name == SET_UP or name == ASK then return true end
	return string.find(name, "-log.", 1, true) ~= nil and there(tern.plugin.data .. "/" .. LOGS_SWITCH)
end

-- a module's body runs once per half (require keeps one copy per VM), so the wrap is made once
local real_write, real_remove = tern.fs.write, tern.fs.remove
do
	local real_set = tern.kv.set
	tern.fs.write = function(path, ...)
		local name = name_in_data(path)
		if not name or outside_rule(name) then return real_write(path, ...) end
		if not set_up() then return nil end
		local out = real_write(path, ...)
		if not set_up() then pcall(real_remove, path) end
		return out
	end
	tern.kv.set = function(...)
		if not set_up() then return nil end
		local out = real_set(...)
		if not set_up() then pcall(real_remove, tern.plugin.data .. "/kv.json") end
		return out
	end
end

local FORMAT = 1
local RECORD = "record.json"
local NOT_SET = "was not set"
local THEME = "ai-event-rings"
local READ_MAX = 4194304
local RING_FILES = { "calls.jsonl", "born.json", "hues.json", "readings.json" }
local ROWS_KEY = "rows" -- the vitals rows a person picked (vitals.luau, setup.luau)
local TEST_MARK = "record-test-mode"
local TEST_IN = "record-test-in.json"
local TEST_OUT = "record-test-out.json"

-- The labels are the setup page's own words for each row.
local THEME_ROW = "Copy the theme file into Tern's themes folder, and pick it."
local GLASS_ROW = "See-through glass: three Tern settings (material, opacity, blur)."
local FONT_ROW = "Font: JetBrains Mono 15, in six Tern settings."

-- Each Tern setting the look sets, in the page's order.
local SETTINGS = {
	{ key = "theme", set = "Dark", label = THEME_ROW },
	{ key = "theme_dark", set = THEME, label = THEME_ROW },
	{ key = "material", set = "Clear", label = GLASS_ROW },
	{ key = "opacity", set = 20, label = GLASS_ROW },
	{ key = "blur", set = 56, label = GLASS_ROW },
	{ key = "font_family", set = "JetBrains Mono", label = FONT_ROW, font = true },
	{ key = "code_font", set = "JetBrains Mono", label = FONT_ROW, font = true },
	{ key = "ui_font", set = "JetBrains Mono", label = FONT_ROW, font = true },
	{ key = "font_size", set = 15, label = FONT_ROW, font = true },
	{ key = "font_weight", set = 500, label = FONT_ROW, font = true },
	{ key = "ui_font_size", set = 13, label = FONT_ROW, font = true },
}
-- Keys whose setting refuses null: they go back by their default.
local NO_NULL = { theme = true }

-- ---------------------------------------------------------------- small helpers

local function data(name)
	return tern.plugin.data .. "/" .. name
end

local function read(path)
	local ok, text = pcall(tern.fs.read, path, READ_MAX)
	if ok and type(text) == "string" then return text end
	return nil
end

local function is_null(v)
	return v == nil or v == tern.json.null
end

-- Two setting values are the same when their JSON text is.
local function same(a, b)
	if is_null(a) or is_null(b) then return is_null(a) and is_null(b) end
	if type(a) == "table" or type(b) == "table" then
		return tern.json.encode(a) == tern.json.encode(b)
	end
	return a == b
end

local function array(t)
	return tern.json.array(t or {})
end

-- Tern's settings folder is two levels above the plugin's own folder (<config>/plugins/<id>).
local function themes_dir()
	local dir = string.gsub(tern.plugin.dir, "[\\/]+$", "")
	local config = string.gsub(dir, "[\\/][^\\/]+[\\/][^\\/]+$", "")
	return config .. "/themes"
end

local function theme_path()
	return themes_dir() .. "/" .. THEME .. ".css"
end

local function theme_source()
	return read(tern.plugin.dir .. "/theme/" .. THEME .. ".css")
end

local function ticked(choice, id)
	local changes = type(choice) == "table" and choice.changes or nil
	if type(changes) ~= "table" then return true end
	return changes[id] ~= false
end

local function is_done(list, id)
	for _, v in ipairs(list) do
		if v == id then return true end
	end
	return false
end

local function line_id(event, path)
	return "line:" .. event .. ":" .. path
end

-- ---------------------------------------------------------------- a small JSON reader
-- It finds where each value sits in the text, so an entry can be spliced in or out and every
-- other byte of the file stays as the person wrote it.

local function skip_ws(s, i)
	while true do
		local b = string.byte(s, i)
		if b == 32 or b == 9 or b == 10 or b == 13 then
			i = i + 1
		else
			return i
		end
	end
end

local function after_string(s, i)
	i = i + 1
	while true do
		local b = string.byte(s, i)
		if b == nil then error("a string in the file never ends") end
		if b == 92 then
			i = i + 2
		elseif b == 34 then
			return i + 1
		else
			i = i + 1
		end
	end
end

-- The node a scan was asked for at this path, or nil. Only the top, `hooks` and `hooks.<event>`
-- are ever asked for, so a path deeper than two keys is never looked up.
local function wanted(path, wants)
	if #path > 2 then return nil end
	return wants[table.concat(path, "\0")]
end

-- Reads the value at i and returns the index just after it. A value whose path is in `wants`
-- gets its node filled in: kind ("object" or "list"), open and close (the bytes of its brackets),
-- and for an object members = { { key, first, last } } (first is the key's first byte, last the
-- value's last), for a list items = { { first, last } }.
local function after_value(s, i, path, wants)
	i = skip_ws(s, i)
	local b = string.byte(s, i)
	if b == 123 then -- {
		local node = wanted(path, wants)
		if node then
			node.kind, node.open, node.members = "object", i, {}
		end
		i = skip_ws(s, i + 1)
		if string.byte(s, i) == 125 then
			if node then node.close = i end
			return i + 1
		end
		while true do
			if string.byte(s, i) ~= 34 then error("a key was expected at byte " .. i) end
			local key_first = i
			local key_end = after_string(s, i)
			local key = tern.json.decode(string.sub(s, i, key_end - 1))
			i = skip_ws(s, key_end)
			if string.byte(s, i) ~= 58 then error("a colon was expected at byte " .. i) end
			table.insert(path, key)
			local stop = after_value(s, skip_ws(s, i + 1), path, wants)
			table.remove(path)
			if node then table.insert(node.members, { key = key, first = key_first, last = stop - 1 }) end
			i = skip_ws(s, stop)
			local sep = string.byte(s, i)
			if sep == 44 then
				i = skip_ws(s, i + 1)
			elseif sep == 125 then
				if node then node.close = i end
				return i + 1
			else
				error("a comma or a closing brace was expected at byte " .. i)
			end
		end
	elseif b == 91 then -- [
		local node = wanted(path, wants)
		if node then
			node.kind, node.open, node.items = "list", i, {}
		end
		i = skip_ws(s, i + 1)
		if string.byte(s, i) == 93 then
			if node then node.close = i end
			return i + 1
		end
		local n = 0
		while true do
			n = n + 1
			table.insert(path, n)
			local first = i
			local stop = after_value(s, first, path, wants)
			table.remove(path)
			if node then table.insert(node.items, { first = first, last = stop - 1 }) end
			i = skip_ws(s, stop)
			local sep = string.byte(s, i)
			if sep == 44 then
				i = skip_ws(s, i + 1)
			elseif sep == 93 then
				if node then node.close = i end
				return i + 1
			else
				error("a comma or a closing bracket was expected at byte " .. i)
			end
		end
	elseif b == 34 then
		return after_string(s, i)
	elseif b == nil then
		error("the file ends where a value was expected")
	else
		local j = i
		while true do
			local c = string.byte(s, j)
			if c and (c == 43 or c == 45 or c == 46 or (c >= 48 and c <= 57)
				or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)) then
				j = j + 1
			else
				break
			end
		end
		if j == i then error("an unknown character at byte " .. i) end
		return j
	end
end

-- One read of a settings file: { top, hooks, lists = { [event] = node } }, each node as
-- after_value fills it, or nil where the file has no such value. It refuses a file that is not
-- JSON, or whose top or `hooks` is not an object, or whose hooks.<event> is not a list.
local function scan(text, events)
	tern.json.decode(text) -- refuses a file that is not JSON before anything is spliced
	local top, hooks, lists, wants = {}, {}, {}, {}
	wants[""], wants["hooks"] = top, hooks
	for _, event in ipairs(events) do
		lists[event] = {}
		wants["hooks\0" .. event] = lists[event]
	end
	local stop = after_value(text, 1, {}, wants)
	if skip_ws(text, stop) <= #text then error("there is more text after the JSON") end
	if top.kind ~= "object" then error("the file does not hold a JSON object") end
	local out = { top = top, hooks = hooks.kind and hooks or nil, lists = {} }
	if out.hooks and hooks.kind ~= "object" then error("the file's hooks is not an object") end
	for _, event in ipairs(events) do
		local node = lists[event]
		if node.kind and node.kind ~= "list" then error("the file's hooks." .. event .. " is not a list") end
		out.lists[event] = node.kind and node or nil
	end
	return out
end

-- The spaces and line ends just before byte `first`.
local function lead_before(text, first)
	local j = first - 1
	while true do
		local b = string.byte(text, j)
		if b == 32 or b == 9 or b == 10 or b == 13 then j = j - 1 else break end
	end
	return string.sub(text, j + 1, first - 1)
end

-- Where `body` (one or more elements) goes as the last of a node's elements: after the last one,
-- with a comma and the same spaces as before it, or just inside the opening bracket.
local function append_at(text, node, elements, body)
	if #elements == 0 then return { at = node.open, text = body } end
	local last = elements[#elements]
	return { at = last.last, text = "," .. lead_before(text, last.first) .. body }
end

-- Each insert { at, text } goes in just after byte `at`; each cut { from, to } takes those bytes
-- out. They never overlap, so they are made from the end of the file back.
local function splice(text, inserts, cuts)
	local edits = {}
	for _, e in ipairs(inserts) do table.insert(edits, { pos = e.at, text = e.text }) end
	for _, c in ipairs(cuts) do table.insert(edits, { pos = c.from, to = c.to }) end
	table.sort(edits, function(a, b) return a.pos > b.pos end)
	for _, e in ipairs(edits) do
		if e.to then
			text = string.sub(text, 1, e.pos - 1) .. string.sub(text, e.to + 1)
		else
			text = string.sub(text, 1, e.pos) .. e.text .. string.sub(text, e.pos + 1)
		end
	end
	return text
end

-- The cuts that take the elements marked in `gone` out of a node's elements and leave the
-- others exactly as they were: a run with a kept element before it goes from just after that
-- element, a run at the front goes up to the next kept element, and all of them go whole.
local function cuts_for(elements, gone)
	local out = {}
	local kept = 0
	for k = 1, #elements do
		if not gone[k] then kept = kept + 1 end
	end
	if kept == 0 then
		if #elements > 0 then table.insert(out, { from = elements[1].first, to = elements[#elements].last }) end
		return out
	end
	local k = 1
	while k <= #elements do
		if gone[k] then
			local run_end = k
			while gone[run_end + 1] do run_end = run_end + 1 end
			if k > 1 then
				table.insert(out, { from = elements[k - 1].last + 1, to = elements[run_end].last })
			else
				table.insert(out, { from = elements[k].first, to = elements[run_end + 1].first - 1 })
			end
			k = run_end + 1
		else
			k = k + 1
		end
	end
	return out
end

local function key_text(name)
	return tern.json.encode(name)
end

-- Claude Code's status line: the top-level member `statusLine` of its settings file.
local STATUS_KEY = "statusLine"

-- The text of an object member's value, from just after its colon to its last byte.
local function member_value(text, m)
	local i = skip_ws(text, after_string(text, m.first))
	return string.sub(text, skip_ws(text, i + 1), m.last)
end

local function find_member(node, key)
	for k, m in ipairs(node and node.members or {}) do
		if m.key == key then return m, k end
	end
	return nil
end

-- The plugin's own entries are found by what they are, never only by their old bytes: a program
-- that decodes and writes the file again (Claude Code does on its first run) changes the layout,
-- the key order and the escapes, never a command's value. A group is the plugin's when its only
-- hook runs exactly the command of the plugin's entry; in a group of several hooks, each hook
-- element that runs exactly that command is the plugin's (see own_hooks); the status line is the
-- plugin's when its command is exactly the plugin's.
local function decoded(text)
	local ok, v = pcall(tern.json.decode, text)
	if ok and type(v) == "table" then return v end
	return nil
end

local function group_command(text)
	local g = decoded(text)
	if not g or type(g.hooks) ~= "table" or #g.hooks ~= 1 or type(g.hooks[1]) ~= "table" then return nil end
	local c = g.hooks[1].command
	return type(c) == "string" and c or nil
end

local function status_command(text)
	local v = decoded(text)
	return v and type(v.command) == "string" and v.command or nil
end

-- Whether a list item's text is the plugin's entry `entry`: the same bytes, or the same command.
local function same_entry(item_text, entry)
	if item_text == entry then return true end
	local want = group_command(entry)
	return want ~= nil and group_command(item_text) == want
end

local function same_status(value_text, entry)
	if value_text == entry then return true end
	local want = status_command(entry)
	return want ~= nil and status_command(value_text) == want
end

-- A group may hold the plugin's hook beside hooks of the person's own (merged by hand, or by a
-- tool that joins an event's groups). The hook elements of the group at list item `item`: its
-- `hooks` list node, each element's place in the whole text, or nil when it holds no such list.
local function group_hooks(text, item)
	local g, hooks = {}, {}
	local ok = pcall(after_value, text, item.first, {}, { [""] = g, ["hooks"] = hooks })
	if not ok or g.kind ~= "object" or hooks.kind ~= "list" then return nil end
	return hooks
end

-- The elements of that group whose `command` is exactly the plugin's entry's: { [k] = true },
-- and how many there are.
local function own_hooks(text, item, entry)
	local want = group_command(entry)
	local hooks = want and group_hooks(text, item)
	local gone, n = {}, 0
	for k, h in ipairs(hooks and hooks.items or {}) do
		local v = decoded(string.sub(text, h.first, h.last))
		if v and v.command == want then gone[k], n = true, n + 1 end
	end
	return gone, n, hooks
end

-- Whether list item `item` holds the plugin's entry: the group is the entry (same_entry), or one
-- of its hooks runs exactly the entry's command.
local function holds_entry(text, item, entry)
	if same_entry(string.sub(text, item.first, item.last), entry) then return true end
	local _, n = own_hooks(text, item, entry)
	return n > 0
end

-- Whether a list item runs the plugin's helper with a command changed by hand: one of its hooks
-- names the helper script the plugin's entry names, yet its command is not the plugin's.
local function changed_entry(item_text, entry)
	local want = group_command(entry)
	if not want then return false end
	local script = string.match(want, "[\"']([^\"']-/helpers/[%w_]+%.py)[\"']")
		or string.match(want, "(/helpers/[%w_]+%.py)")
	local g = decoded(item_text)
	if not script or not g or type(g.hooks) ~= "table" then return false end
	for _, h in ipairs(g.hooks) do
		local c = type(h) == "table" and h.command or nil
		if type(c) == "string" and c ~= want and string.find(c, script, 1, true) then return true end
	end
	return false
end

-- The folder a settings file sits in, or nil for a bare name.
local function parent_of(path)
	return string.match(path, "^(.*)[/\\][^/\\]+$")
end

-- "missing" when the folder of a file that is not there is not there either (an agent installed
-- and never opened, or a CLAUDE_CONFIG_DIR naming a folder not made yet): the add makes it, and
-- the way back takes it out again once nothing is left in it.
local function dir_was(path)
	local dir = parent_of(path)
	if dir and dir ~= "" and not tern.fs.exists(dir) then return "missing" end
	return nil
end

-- Takes out a folder the plugin made, only while nothing is in it.
local function remove_made_dir(path)
	local dir = parent_of(path)
	if not dir or dir == "" or not tern.fs.exists(dir) then return end
	local ok, names = pcall(tern.fs.list, dir)
	if ok and type(names) == "table" and #names == 0 then pcall(tern.fs.remove, dir) end
end

-- A live part: one of the plugin's lines, or the status line it sets. Neither is the look.
local function is_live(c)
	return c.kind == "line" or c.kind == "status_line"
end

-- Adds each { event, entry } of `adds` as the last entry of hooks.<event> in one write of the
-- file, so the file gets every line or none. An event with no list gets one; a file with no
-- `hooks` object gets one; a file that is not there is made. An entry already there is not added
-- again. An add marked `status` is the status line: it goes in as the top-level `statusLine`
-- only when the file has none, and is never put over a status line of the person's own. Returns
-- what became of the status line: "added", "held" (the plugin's is already there), "own" (one of
-- the person's own is there, left as it is) or nil (no status line asked for).
-- A refusal is raised as { cause, sentence } (see refuse), so the page can say why. The causes:
--   locked        the file is there and cannot be read or written
--   not_settings  the file is not JSON, or its hooks are laid out another way
--   folder        the file and its folder are missing, and the folder could not be made
--   folder_locked the file is missing and its folder is there, but the file cannot be made in it
--   agent_folder  the file and its folder are missing, and `keep_dir` asks that no folder be made
--                 (the agent was found only by its command, so its folder may be another one)
--   splice        the file with the lines spliced in does not decode: the plugin's own fault
-- `keep_dir` is true when a missing folder must not be made.
local function refuse(cause, sentence)
	error({ cause = cause, sentence = sentence }, 0)
end

local function add_lines(path, adds, keep_dir)
	local text = read(path)
	local made = false
	if not text then
		if tern.fs.exists(path) then refuse("locked", "the file could not be read") end
		-- a file that is not there is made, and its folder first when that is not there either
		local dir = parent_of(path)
		if dir and dir ~= "" and not tern.fs.exists(dir) then
			if keep_dir then refuse("agent_folder", "its folder is not there, and none was made") end
			pcall(tern.fs.mkdir, dir)
			if not tern.fs.exists(dir) then refuse("folder", "its folder could not be made") end
		end
		text, made = "{}\n", true
	end
	local events, status = {}, nil
	for _, a in ipairs(adds) do
		if a.status then status = a else table.insert(events, a.event) end
	end
	local okf, f = pcall(scan, text, events)
	if not okf then refuse("not_settings", tostring(f)) end
	local inserts, new_lists, top_adds = {}, {}, {}
	for _, a in ipairs(adds) do
		if not a.status then
			local list = f.lists[a.event]
			local held = false
			for _, item in ipairs(list and list.items or {}) do
				if holds_entry(text, item, a.entry) then held = true end
			end
			if held then
				-- already in place
			elseif list then
				table.insert(inserts, append_at(text, list, list.items, a.entry))
			else
				table.insert(new_lists, key_text(a.event) .. ": [" .. a.entry .. "]")
			end
		end
	end
	if #new_lists > 0 then
		local body = table.concat(new_lists, ", ")
		if f.hooks then
			table.insert(inserts, append_at(text, f.hooks, f.hooks.members, body))
		else
			table.insert(top_adds, '"hooks": {' .. body .. "}")
		end
	end
	local outcome = nil
	if status then
		local m = find_member(f.top, STATUS_KEY)
		if not m then
			table.insert(top_adds, key_text(STATUS_KEY) .. ": " .. status.entry)
			outcome = "added"
		elseif same_status(member_value(text, m), status.entry) then
			outcome = "held"
		else
			outcome = "own"
		end
	end
	if #top_adds > 0 then
		table.insert(inserts, append_at(text, f.top, f.top.members, table.concat(top_adds, ", ")))
	end
	if #inserts == 0 then return outcome end
	local new = splice(text, inserts, {})
	local okd, errd = pcall(tern.json.decode, new)
	if not okd then refuse("splice", "the lines spliced in did not make valid JSON: " .. tostring(errd)) end
	local okw, err = pcall(tern.fs.write, path, new)
	if not okw then
		-- a file that is there and cannot be written is held or set so it cannot be changed; a
		-- file that could not be made in a folder that is there sits in a folder that cannot be
		-- changed
		if made then refuse("folder_locked", tostring(err)) end
		refuse("locked", tostring(err))
	end
	return outcome
end

-- Takes the plugin's lines out of one file in one write, leaving every other byte as it was.
-- `outs` is a list of { event, entry, list_was, hooks_was, file_was } (the last three are
-- "missing" when the plugin's add made that list, that `hooks` object or that file). Each entry
-- of hooks.<event> that is `entry` (the same bytes, or the same command: see same_entry) goes,
-- in a file written again since as much as in one the plugin left as it was; a list the plugin made goes once it is
-- empty, then a `hooks` object the plugin made once it is empty, then a file the plugin made once
-- nothing is left in it. An out marked `status` is the status line: the top-level `statusLine`
-- goes only while its text is exactly the plugin's. Returns what became of the status line:
-- "out" (taken out), "absent" (not there), "changed" (a status line someone set since, left as
-- it is) or nil (no status line asked for), and the events whose entry was changed by hand (a
-- group that runs the plugin's helper with another command), each left as it is.
local function cut_lines(path, outs)
	local status = nil
	for _, o in ipairs(outs) do
		if o.status then status = o end
	end
	local text = read(path)
	if not text then
		if not tern.fs.exists(path) then return status and "absent" or nil, {} end -- nothing of the plugin's can be in it
		error("the file could not be read")
	end
	local events, by_event = {}, {}
	local hooks_made, file_made, dir_made = false, false, false
	for _, o in ipairs(outs) do
		if o.file_was == "missing" then file_made = true end
		if o.dir_was == "missing" then dir_made = true end
		if not o.status then
			if not by_event[o.event] then
				table.insert(events, o.event)
				by_event[o.event] = { entries = {}, made = false }
			end
			table.insert(by_event[o.event].entries, o.entry)
			if o.list_was == "missing" then by_event[o.event].made = true end
			if o.hooks_was == "missing" then hooks_made = true end
		end
	end
	local f = scan(text, events)
	local cuts, lists_gone, changed = {}, {}, {}
	for _, event in ipairs(events) do
		local list = f.lists[event]
		if list then
			local gone, left = {}, 0
			for k, item in ipairs(list.items) do
				local item_text = string.sub(text, item.first, item.last)
				local inner, hooks = {}, nil
				for _, entry in ipairs(by_event[event].entries) do
					if same_entry(item_text, entry) then
						gone[k] = true
					else
						-- a group of several hooks: the plugin's hook elements go, the rest stay
						local own, n, h = own_hooks(text, item, entry)
						if n > 0 then
							hooks = h
							for j in pairs(own) do inner[j] = true end
						end
						if changed_entry(item_text, entry) then changed[event] = true end
					end
				end
				if not gone[k] and hooks then
					local kept = 0
					for j = 1, #hooks.items do
						if not inner[j] then kept = kept + 1 end
					end
					if kept == 0 then
						gone[k] = true -- the group is left empty: it goes whole
					else
						for _, c in ipairs(cuts_for(hooks.items, inner)) do table.insert(cuts, c) end
					end
				end
				if not gone[k] then left = left + 1 end
			end
			if left == 0 and by_event[event].made then
				lists_gone[event] = true
			else
				for _, c in ipairs(cuts_for(list.items, gone)) do table.insert(cuts, c) end
			end
		end
	end
	-- the lists the plugin made, as members of `hooks`
	local member_gone, members_left = {}, 0
	for k, m in ipairs(f.hooks and f.hooks.members or {}) do
		if lists_gone[m.key] then member_gone[k] = true else members_left = members_left + 1 end
	end
	local hooks_whole = f.hooks ~= nil and members_left == 0 and hooks_made
	if hooks_whole then
		-- the whole `hooks` object goes: only its member of the top object is cut
		cuts = {}
	elseif f.hooks then
		for _, c in ipairs(cuts_for(f.hooks.members, member_gone)) do table.insert(cuts, c) end
	end
	-- the members of the top object that go: a `hooks` the plugin made, and the plugin's status line
	local outcome = status and "absent" or nil
	local top_gone, top_left, any_top = {}, 0, false
	for k, m in ipairs(f.top.members) do
		local gone = false
		if m.key == "hooks" and hooks_whole then
			gone = true
		elseif status and m.key == STATUS_KEY then
			if same_status(member_value(text, m), status.entry) then
				gone, outcome = true, "out"
			else
				outcome = "changed"
			end
		end
		if gone then
			top_gone[k], any_top = true, true
		else
			top_left = top_left + 1
		end
	end
	if any_top then
		if top_left == 0 and file_made then
			tern.fs.remove(path)
			if dir_made then remove_made_dir(path) end
			return outcome, changed
		end
		for _, c in ipairs(cuts_for(f.top.members, top_gone)) do table.insert(cuts, c) end
	end
	if #cuts == 0 then return outcome, changed end
	local new = splice(text, {}, cuts)
	tern.json.decode(new)
	tern.fs.write(path, new)
	return outcome, changed
end

-- Whether any of `outs` (the plugin's entries, found as cut_lines finds them) is in the file now.
local function still_there(path, outs)
	local text = read(path)
	if not text then
		if not tern.fs.exists(path) then return false end
		error("the file could not be read again")
	end
	local events = {}
	for _, o in ipairs(outs) do
		if not o.status then table.insert(events, o.event) end
	end
	local f = scan(text, events)
	for _, o in ipairs(outs) do
		if o.status then
			local m = find_member(f.top, STATUS_KEY)
			if m and same_status(member_value(text, m), o.entry) then return true end
		else
			local list = f.lists[o.event]
			for _, item in ipairs(list and list.items or {}) do
				if holds_entry(text, item, o.entry) then return true end
			end
		end
	end
	return false
end

-- cut_lines, then the file read again: the lines count as out only when none of the plugin's
-- entries is found in it any more.
local function take_lines_out(path, outs)
	local outcome, changed = cut_lines(path, outs)
	if still_there(path, outs) then error("the plugin's lines are still in the file") end
	return outcome, changed
end

-- ---------------------------------------------------------------- the record file

-- (record or nil, "present" | "missing" | "unreadable")
local function load_record()
	local path = data(RECORD)
	if not tern.fs.exists(path) then return nil, "missing" end
	local text = read(path)
	if not text then return nil, "unreadable" end
	local ok, rec = pcall(tern.json.decode, text)
	if not ok or type(rec) ~= "table" or rec.format ~= FORMAT or type(rec.changes) ~= "table"
		or (rec.state ~= "applying" and rec.state ~= "on" and rec.state ~= "back") then
		return nil, "unreadable"
	end
	return rec, "present"
end

-- `wait` (optional) is the theme wait's outcome: { state = "waiting" | "set" | "gave_up",
-- pending = ids, failed = ids, why = { [id] = sentence } }.
local function save_record(state, changes, wait)
	local list = {}
	for _, c in ipairs(changes) do
		table.insert(list, { id = c.id, kind = c.kind, where = c.where, before = c.before,
			set = c.set, label = c.label, unset = c.unset == true, event = c.event,
			placed = c.placed, list_was = c.list_was, hooks_was = c.hooks_was, file_was = c.file_was,
			dir_was = c.dir_was })
	end
	tern.fs.write(data(RECORD), tern.json.encode({ format = FORMAT, state = state, at = os.time(),
		changes = array(list), wait = wait }, true) .. "\n")
end

-- ---------------------------------------------------------------- plan

local function plan_changes(cx, choice)
	local out = {}
	local listed = cx.settings:list()
	local font = type(choice) == "table" and choice.font == true
	for _, s in ipairs(SETTINGS) do
		if ticked(choice, s.key) and (font or not s.font) then
			local now = listed[s.key]
			table.insert(out, { id = s.key, kind = "setting", where = s.key,
				before = is_null(now) and NOT_SET or now, unset = is_null(now), set = s.set,
				label = s.label })
		end
	end
	if ticked(choice, "theme_file") then
		local where = theme_path()
		local now = read(where)
		table.insert(out, { id = "theme_file", kind = "theme_file", where = where,
			before = now or NOT_SET, unset = now == nil, set = theme_source(), label = THEME_ROW })
	end
	-- A line: whether its entry is already there, and whether its list, the `hooks` object and
	-- the file itself are there before the plugin adds anything ("missing" when not), so the way
	-- back takes out only what the plugin made.
	local lines = type(choice) == "table" and choice.lines or nil
	if type(lines) == "table" then
		-- one read and one scan per file
		local files = {}
		for _, l in ipairs(lines) do
			local file = files[l.path]
			if not file then
				file = { events = {} }
				files[l.path] = file
			end
			table.insert(file.events, l.event)
		end
		for path, file in pairs(files) do
			file.text = read(path)
			if file.text then file.ok, file.scan = pcall(scan, file.text, file.events) end
		end
		for _, l in ipairs(lines) do
			local file = files[l.path]
			local text = file.text
			local present, list_was, hooks_was, file_was = false, nil, nil, nil
			if text then
				local ok, f = file.ok, file.scan
				if ok then
					local list = f.lists[l.event]
					for _, item in ipairs(list and list.items or {}) do
						if holds_entry(text, item, l.entry) then present = true end
					end
					if not list then list_was = "missing" end
					if not f.hooks then hooks_was = "missing" end
				end
			elseif not tern.fs.exists(l.path) then
				list_was, hooks_was, file_was = "missing", "missing", "missing"
			end
			table.insert(out, { id = line_id(l.event, l.path), kind = "line", where = l.path,
				event = l.event, before = present and "present" or NOT_SET, unset = not present,
				set = l.entry, label = l.event, list_was = list_was, hooks_was = hooks_was,
				file_was = file_was, dir_was = file_was and dir_was(l.path) or nil,
				keep_dir = l.keep_dir == true })
		end
	end
	-- The status line: planned only while the file holds no status line of the person's own.
	local sl = type(choice) == "table" and choice.status_line or nil
	if type(sl) == "table" and type(sl.path) == "string" and type(sl.entry) == "string" then
		local text = read(sl.path)
		local present, own, file_was = false, false, nil
		if text then
			local ok, f = pcall(scan, text, {})
			local m = ok and find_member(f.top, STATUS_KEY) or nil
			if m and same_status(member_value(text, m), sl.entry) then
				present = true
			elseif m then
				own = true
			end
		elseif not tern.fs.exists(sl.path) then
			file_was = "missing"
		end
		if not own then
			table.insert(out, { id = line_id(STATUS_KEY, sl.path), kind = "status_line", where = sl.path,
				event = STATUS_KEY, before = present and "present" or NOT_SET, unset = not present,
				set = sl.entry, label = STATUS_KEY, file_was = file_was,
				dir_was = file_was and dir_was(sl.path) or nil, keep_dir = sl.keep_dir == true })
		end
	end
	return out
end

local function public(changes)
	local out = {}
	for _, c in ipairs(changes) do
		table.insert(out, { id = c.id, kind = c.kind, where = c.where, before = c.before,
			set = c.set, label = c.label })
	end
	return array(out)
end

function M.plan(cx, choice)
	return public(plan_changes(cx, choice))
end

-- ---------------------------------------------------------------- status

-- Whether the record's live parts are in place: the record is not put back and at least one of
-- its lines was added (`placed`). Also whether it holds any change of the look itself.
local function record_parts(rec)
	local look, lines, any_line, all_placed = false, false, false, true
	if rec and rec.state ~= "back" then
		for _, c in ipairs(rec.changes) do
			if is_live(c) then
				any_line = true
				if c.placed == true then lines = true else all_placed = false end
			else
				look = true
			end
		end
	end
	return look, lines, any_line, any_line and all_placed
end

-- `on` is whether the look is on: a record holding only live lines (added from the live parts
-- page) is not the look. `lines` is whether any of the plugin's live lines is in place, and
-- `lines_all` whether every one of them is. `wait` is the theme wait's outcome from the record
-- (see save_record), or nil when no setting waited on the theme.
function M.status(_cx)
	local rec, how = load_record()
	local look, lines, any_line, lines_all = record_parts(rec)
	local live = rec ~= nil and (rec.state == "on" or rec.state == "applying")
	return { on = live and (look or not any_line), lines = lines, lines_all = lines_all,
		record = how, wait = rec and type(rec.wait) == "table" and rec.wait or nil }
end

-- ---------------------------------------------------------------- apply

-- Tern takes a theme name only once its themes list holds it, and a window command has 50 ms.
-- So a setting that names the theme waits on tern.timer, one short tick every THEME_GAP_MS.
-- What Tern does (Tern 0.9.40 on Windows, measured 6 Dec 2026):
--   a fresh Tern has no themes folder, and it misses a first file written along with its folder;
--   the same file written again a moment later is listed in about 0.6 s;
--   a settings reload between the two writes keeps the file from being listed;
--   Tern lists the file by itself about 26 to 30 s after the write.
-- So the wait never reloads the settings. On its first tick it makes the themes folder and writes
-- the theme file once more (never in the same command as the first write), then reads the list
-- on each tick. Once the
-- theme is listed, it sets the settings in one save and runs Tern's reload. It keeps reading for
-- THEME_TICKS ticks (at least 45 s, since a tick never comes early), so Tern's own late listing
-- still lands, then gives up and names why in the record's `wait`.
local THEME_GAP_MS = 250
local THEME_TICKS = 180
-- Every Tern window runs the window half, so a wait running in one window is seen by the next
-- window to start. While it waits, the wait writes a beat (the clock in seconds) into a small
-- file of its own in the data folder, BEAT, every BEAT_TICKS ticks (about once a second), so
-- record.json, the only copy of the values from before, is written only at the wait's start and
-- end: Tern's tern.fs.write is not atomic, and tern.fs offers no rename (Tern 0.9.40's types).
-- The record's `wait` keeps the beat of the wait's start. At window start the newer of the two
-- beats, older than STALE_S seconds, means no window is running that wait; a younger one, or a
-- beat file that does not read whole (a write cut short), is looked at again after LOOK_MS, and
-- the wait ends only if the beat file's text has not changed.
local BEAT = "theme-wait-beat.json"
local BEAT_TICKS = 4
local STALE_S = 5
local LOOK_MS = 5000
local INSPECT_MS = 5000 -- the most `tern inspect` may take before its list counts as unread

-- The beat names the window running the wait (its window key, "" for the first window), so a
-- window that starts while it runs can ask Tern whether that window is still open.
local function write_beat(c)
	local ok, key = pcall(function() return c:window_key() end)
	pcall(tern.fs.write, data(BEAT), tern.json.encode({ beat = os.time(),
		window = ok and type(key) == "string" and key or nil }) .. "\n")
end

local function clear_beat()
	pcall(function()
		if tern.fs.exists(data(BEAT)) then tern.fs.remove(data(BEAT)) end
	end)
end

-- (text or nil, beat or nil, torn): the beat file's text as read, its beat, and whether it is
-- there but does not read whole.
local function read_beat()
	local text = read(data(BEAT))
	if not text then return nil, nil, false end
	local ok, v = pcall(tern.json.decode, text)
	local beat = ok and type(v) == "table" and tonumber(v.beat) or nil
	return text, beat, beat == nil
end
-- A newer "on" ends an older wait.
local wait_seq = 0

local function theme_listed(cx)
	local ok, list = pcall(function() return cx.settings:themes() end)
	if not ok or type(list) ~= "table" then return false end
	for _, name in ipairs(list) do
		if name == THEME then return true end
	end
	return false
end

local log_lines = {}
local function log(text)
	table.insert(log_lines, os.date("!%Y-%m-%dT%H:%M:%SZ") .. " " .. text)
	while #log_lines > 50 do table.remove(log_lines, 1) end
	pcall(tern.fs.write, tern.plugin.data .. "/record-log.txt", table.concat(log_lines, "\n") .. "\n")
end

-- Writes the wait's outcome into the record, unless the record has moved on (gone, or back), and
-- takes the beat file away.
local function end_wait(wait)
	local rec = load_record()
	if rec and rec.state ~= "back" then pcall(save_record, rec.state, rec.changes, wait) end
	clear_beat()
end

-- One tick of the wait. `tick` counts from 1; `ids` are the pending settings' ids; `file` is
-- the theme file change this "on" placed, or nil.
local function wait_tick(cx, seq, patch, ids, file, tick)
	tern.timer(THEME_GAP_MS, function(tcx)
		if seq ~= wait_seq then return end
		local c = tcx or cx
		local rec = load_record()
		if not rec or rec.state == "back" then return end
		-- Another window ended this wait, or a newer "on" left no wait: this one stops.
		if type(rec.wait) ~= "table" or rec.wait.state ~= "waiting" then return end
		if theme_listed(c) then
			local ok, err = pcall(function() return c.settings:set_many(patch) end)
			if ok then
				pcall(function() c:command("reload_config") end)
				end_wait({ state = "set", pending = array(), failed = array(), why = {} })
			else
				local why = {}
				for _, id in ipairs(ids) do why[id] = "Tern did not take the setting: " .. tostring(err) end
				end_wait({ state = "gave_up", pending = array(), failed = array(ids), why = why })
			end
			log("theme listed on tick " .. tick .. ", settings set: " .. tostring(ok)
				.. (ok and "" or " " .. tostring(err)))
			return
		end
		if tick == 1 and file then
			-- The same text again, and only over the file this "on" placed. The folder is made
			-- again first (it is already there): without that step Tern did not list the file
			-- until its own late listing (measured on Tern 0.9.40, 6 Dec 2026).
			local wrote = false
			if read(file.where) == file.set then
				wrote = pcall(function()
					tern.fs.mkdir(themes_dir())
					tern.fs.write(file.where, file.set)
				end)
			end
			log("theme not listed yet: file written again " .. tostring(wrote))
		end
		if tick == 1 or tick % BEAT_TICKS == 0 then write_beat(c) end
		if tick >= THEME_TICKS then
			local why = {}
			for _, id in ipairs(ids) do
				why[id] = "Tern did not list the theme file in its themes folder, so this setting was not made."
			end
			end_wait({ state = "gave_up", pending = array(), failed = array(ids), why = why })
			log("theme not listed after " .. tick .. " ticks: gave up")
			return
		end
		wait_tick(cx, seq, patch, ids, file, tick + 1)
	end)
end

local function set_when_listed(cx, patch, ids, file)
	wait_seq = wait_seq + 1
	wait_tick(cx, wait_seq, patch, ids, file, 1)
end

-- `halt` is for the test command only: "after_record" stops between the record's write and the
-- first change, as a crash there would.
local function apply(cx, choice, halt)
	-- cause: per line id that failed, why its file refused it (one of add_lines' causes), for the
	-- page's words
	local done, failed, why, cause = {}, {}, {}, {}
	local function fail(id, sentence)
		table.insert(failed, id)
		why[id] = sentence
	end
	local fresh = plan_changes(cx, choice)
	local rec, how = load_record()
	if how == "unreadable" then
		for _, c in ipairs(fresh) do
			fail(c.id, "The saved record of old values cannot be read, so nothing was changed.")
		end
		return { ok = false, done = array(done), failed = array(failed), why = why }
	end
	-- While a record is live (on, or stopped while applying), its values from before stand: a
	-- second "on" must not save the plugin's own values as the old ones. A line its file refused
	-- (placed false) takes this plan's reading instead: the press it failed on may not have been
	-- able to read the file, so its list_was, hooks_was, file_was and dir_was may be wrong. A line
	-- with no placed at all (a stop between the record's write and the add) keeps the record's.
	local fresh_by_id = {}
	for _, c in ipairs(fresh) do fresh_by_id[c.id] = c end
	local changes, by_id = {}, {}
	if rec and rec.state ~= "back" then
		for _, c in ipairs(rec.changes) do
			if is_live(c) and c.placed == false and fresh_by_id[c.id] then c = fresh_by_id[c.id] end
			table.insert(changes, c)
			by_id[c.id] = true
		end
	end
	for _, c in ipairs(fresh) do
		if not by_id[c.id] then
			table.insert(changes, c)
			by_id[c.id] = c
		end
	end
	-- An ask that adds only live lines leaves the theme wait as it stands.
	local look_ask = false
	for _, c in ipairs(fresh) do
		if not is_live(c) then look_ask = true end
	end
	local kept_wait = nil
	if not look_ask and rec and rec.state ~= "back" and type(rec.wait) == "table" then kept_wait = rec.wait end
	save_record("applying", changes, kept_wait)
	if halt == "after_record" then error("halted after the record was written, for the test") end

	-- The files first: Tern refuses `theme_dark` for a theme its themes folder does not hold yet.
	for _, c in ipairs(fresh) do
		if c.kind == "theme_file" then
			local ok, err = pcall(function()
				if type(c.set) ~= "string" then error("the plugin's theme file is missing") end
				tern.fs.mkdir(themes_dir())
				tern.fs.write(c.where, c.set)
			end)
			if ok then table.insert(done, c.id) else fail(c.id, "The theme file was not placed: " .. tostring(err)) end
		end
	end
	-- The live lines and the status line, one write per file, so a file gets all of them or none.
	local line_files, line_order = {}, {}
	for _, c in ipairs(fresh) do
		if is_live(c) then
			if not line_files[c.where] then
				line_files[c.where] = {}
				table.insert(line_order, c.where)
			end
			table.insert(line_files[c.where], c)
		end
	end
	local status_own = false
	for _, path in ipairs(line_order) do
		local adds, keep_dir = {}, false
		for _, c in ipairs(line_files[path]) do
			table.insert(adds, { event = c.event, entry = c.set, status = c.kind == "status_line" })
			if c.keep_dir then keep_dir = true end
		end
		local ok, err = pcall(add_lines, path, adds, keep_dir)
		for _, c in ipairs(line_files[path]) do
			if ok and c.kind == "status_line" and err == "own" then
				-- a status line of the person's own came in since the plan: it stays, and the
				-- record keeps nothing of the plugin's for it
				status_own = true
			elseif ok then
				table.insert(done, c.id)
			else
				local refused = type(err) == "table" and err or {}
				fail(c.id, "The line was not added: " .. tostring(refused.sentence or err))
				cause[c.id] = refused.cause
			end
		end
	end
	if status_own then
		local kept = {}
		for _, c in ipairs(changes) do
			if not (c.kind == "status_line" and line_files[c.where] and c.unset) then table.insert(kept, c) end
		end
		changes = kept
	end
	-- Each line in the record says whether it is in place now.
	for _, c in ipairs(changes) do
		if is_live(c) and line_files[c.where] then
			c.placed = is_done(done, c.id) or c.placed == true
		end
	end
	-- Tern's settings, all in one save, then Tern's own reload. When a setting names the theme
	-- and Tern does not list it yet:
	--   this "on" placed the theme file: every setting goes in `pending` and the wait above sets
	--     them together once Tern lists it (a save and reload before Tern lists the new theme
	--     keeps it from being listed). The record's `wait` says how the wait ended.
	--   this "on" placed no theme file: nothing would get the theme listed, so each setting that
	--     names the theme fails at once and the others go in the one save, with no wait.
	local file_placed = false
	for _, c in ipairs(fresh) do
		if c.kind == "theme_file" and is_done(done, c.id) then file_placed = true end
	end
	local names_theme = false
	for _, c in ipairs(fresh) do
		if c.kind == "setting" and c.set == THEME then names_theme = true end
	end
	local unlisted = names_theme and not theme_listed(cx)
	local wait = unlisted and file_placed
	local patch, keys, later, pending = {}, {}, {}, {}
	for _, c in ipairs(fresh) do
		if c.kind == "setting" and unlisted and not file_placed and c.set == THEME then
			fail(c.id, "This setting needs the theme file, which this turn on left out.")
		elseif c.kind == "setting" and wait then
			later[c.where] = c.set
			table.insert(pending, c.id)
		elseif c.kind == "setting" then
			patch[c.where] = c.set
			table.insert(keys, c.id)
		end
	end
	if #keys > 0 then
		local ok, err = pcall(function() return cx.settings:set_many(patch) end)
		if ok then
			pcall(function() cx:command("reload_config") end)
			for _, id in ipairs(keys) do table.insert(done, id) end
		else
			for _, id in ipairs(keys) do
				fail(id, "Tern did not take the setting: " .. tostring(err))
			end
		end
	end
	if #pending > 0 then
		save_record("on", changes, { state = "waiting", pending = array(pending), failed = array(),
			why = {}, beat = os.time() })
		write_beat()
		local file = nil
		for _, c in ipairs(fresh) do
			if c.kind == "theme_file" and type(c.set) == "string" and is_done(done, c.id) then file = c end
		end
		set_when_listed(cx, later, pending, file)
	else
		save_record("on", changes, kept_wait)
	end
	return { ok = #failed == 0, done = array(done), failed = array(failed), why = why,
		cause = cause, pending = array(pending) }
end

-- A person's choice sets the plugin up, first: set-up.json if it is missing, then, if they are
-- missing, doctor.json from the machine check's answer kept in memory (`doctor`, its text) and,
-- when the setup page has shown the daily check's line (`listed`), the store's check_listed.
-- opts = { doctor = <text> or nil, listed = true or nil }, or nil.
function M.set_up_now(opts)
	opts = type(opts) == "table" and opts or {}
	if not set_up() then
		pcall(real_write, data(SET_UP), tern.json.encode({ format = 1, at = os.time() }) .. "\n")
	end
	local doctor = data("doctor.json")
	if type(opts.doctor) == "string" and opts.doctor ~= "" and not there(doctor) then
		pcall(tern.fs.write, doctor, opts.doctor)
	end
	if opts.listed == true then
		local ok, was = pcall(tern.kv.get, "check_listed")
		if not ok or was ~= true then pcall(tern.kv.set, "check_listed", true) end
	end
end

function M.apply(cx, choice)
	M.set_up_now()
	return apply(cx, choice, nil)
end

-- ---------------------------------------------------------------- back

local function every_value(cx)
	local all = { changes = {}, font = true }
	local out = {}
	for _, c in ipairs(plan_changes(cx, all)) do
		table.insert(out, { id = c.id, kind = c.kind, where = c.where, set = c.set, label = c.label })
	end
	return array(out)
end

-- after_set (the record test only): a function run straight after Tern's settings write, as
-- another writer that changes a value before the read back.
-- Once "Put everything back" ends with nothing refused and nothing left as the person changed
-- it, the data folder is emptied of every file the plugin wrote there: the record, the store
-- (Tern's kv.json, written only by the plugin's own tern.kv.set; Tern writes no file of its own
-- there, and keeps the empty folder after its remove line: measured on Tern 0.9.40, 7 Dec 2026),
-- the machine check's doctor.json, the ring files and the logs. A record with anything refused
-- or left stays, with set-up.json, so the way back can run again and name it. set-up.json goes
-- first: a write racing the empty, from any window or helper, then finds it gone when it looks
-- again after its write, and removes its own file (the gate at the top of this file). Nothing is
-- written again until the person's next choice (M.set_up_now). A test road's own files (a name
-- holding "-test-": its marker, its asks and answers) stay; only a test makes them.

-- The person's own header lines (rings.luau reads them; README "of your own"): the plugin never
-- writes this file, so the empty leaves it, byte for byte.
local PRIVATE = "private.json"

-- Empties the data folder as above; true when the person's own private.json is still there.
local function empty_data()
	local dir = tern.plugin.data
	pcall(real_remove, data(SET_UP))
	local ok, names = pcall(tern.fs.list, dir)
	if ok and type(names) == "table" then
		for _, name in ipairs(names) do
			if type(name) == "string" and name ~= "" and name ~= PRIVATE
				and not string.find(name, "-test-", 1, true) then
				pcall(real_remove, dir .. "/" .. name)
			end
		end
	end
	local okp, there = pcall(tern.fs.exists, data(PRIVATE))
	return okp and there == true
end

function M.back(cx, after_set)
	local rec, how = load_record()
	if not rec then
		return { ok = false, state = how == "missing" and "no_record" or "unreadable",
			restored = array(), left = array(), manual = every_value(cx), live = nil }
	end
	local restored, left, failed = {}, {}, {}
	local listed = cx.settings:list()
	local patch, patched = {}, {}
	local has_line = false
	-- the plugin's own lines, gathered per file: each file is read and written once
	local outs, out_order = {}, {}
	for _, c in ipairs(rec.changes) do
		if c.kind == "setting" then
			local now = listed[c.where]
			local before = c.unset and tern.json.null or c.before
			if same(now, c.set) and not same(now, before) then
				if c.unset and NO_NULL[c.where] then
					local okd, d = pcall(function() return cx.settings:describe(c.where) end)
					patch[c.where] = okd and type(d) == "table" and d.default or tern.json.null
				else
					patch[c.where] = before
				end
				table.insert(patched, c.id)
			elseif same(now, before) then
				table.insert(restored, c.id)
			else
				table.insert(left, { id = c.id, kind = c.kind, where = c.where, label = c.label,
					now = is_null(now) and NOT_SET or now })
			end
		elseif c.kind == "theme_file" then
			local now = read(c.where)
			if now ~= nil and now == c.set then
				local ok = pcall(function()
					if c.unset then tern.fs.remove(c.where) else tern.fs.write(c.where, c.before) end
				end)
				table.insert(ok and restored or failed, c.id)
			elseif (c.unset and now == nil) or (not c.unset and now == c.before) then
				table.insert(restored, c.id)
			else
				table.insert(left, { id = c.id, kind = c.kind, where = c.where, label = c.label })
			end
		elseif is_live(c) then
			has_line = true
			if c.unset then
				if not outs[c.where] then
					outs[c.where] = {}
					table.insert(out_order, c.where)
				end
				table.insert(outs[c.where], c)
			else
				table.insert(restored, c.id) -- the entry was there before the plugin: it stays
			end
		end
	end
	-- A line that could not be taken out names its file in `where`.
	local where, why = {}, {}
	for _, path in ipairs(out_order) do
		local list = {}
		for _, c in ipairs(outs[path]) do
			table.insert(list, { event = c.event, entry = c.set, list_was = c.list_was,
				hooks_was = c.hooks_was, file_was = c.file_was, dir_was = c.dir_was,
				status = c.kind == "status_line" })
		end
		local ok, err, changed = pcall(take_lines_out, path, list)
		changed = type(changed) == "table" and changed or {}
		for _, c in ipairs(outs[path]) do
			if ok and c.kind == "status_line" and err == "changed" then
				-- a status line set since the plugin set its own: left alone and named
				table.insert(left, { id = c.id, kind = c.kind, where = c.where, label = c.label })
			elseif ok and c.kind == "line" and changed[c.event] then
				-- the plugin's entry with its command changed by hand: left alone and named
				table.insert(left, { id = c.id, kind = c.kind, where = c.where, label = c.label,
					event = c.event })
			elseif ok then
				table.insert(restored, c.id)
			else
				table.insert(failed, c.id)
				where[c.id] = path
				why[c.id] = "The line was not taken out: " .. tostring(err)
			end
		end
	end
	if #patched > 0 then
		local ok = pcall(function() return cx.settings:set_many(patch) end)
		if ok then
			pcall(function() cx:command("reload_config") end)
			if after_set then pcall(after_set, cx) end
			-- read back: a setting counts as back only when Tern's own list holds the value written
			local okl, held = pcall(function() return cx.settings:list() end)
			held = okl and type(held) == "table" and held or {}
			for _, id in ipairs(patched) do
				local want, now = patch[id], held[id]
				if (is_null(want) and is_null(now)) or same(now, want) then
					table.insert(restored, id)
				else
					table.insert(failed, id)
				end
			end
		else
			for _, id in ipairs(patched) do table.insert(failed, id) end
		end
	end
	for _, name in ipairs(RING_FILES) do
		if tern.fs.exists(data(name)) then pcall(tern.fs.remove, data(name)) end
	end
	-- the vitals back to none picked, so no helper writes readings.json again until a person
	-- picks a row (vitals.luau reads this store key on each run)
	pcall(tern.kv.set, ROWS_KEY, array())
	clear_beat()
	save_record("back", rec.changes)
	local emptied = #failed == 0 and #left == 0
	local private_kept = false
	if emptied then private_kept = empty_data() end
	return { ok = #failed == 0, state = "back", restored = array(restored), left = array(left),
		manual = array(), live = has_line and "taken_out" or "never_set_up",
		failed = array(failed), where = where, why = why, emptied = emptied,
		private_kept = private_kept }
end

-- ---------------------------------------------------------------- the test command

local function run_test(cx)
	local out = { n = nil, verb = nil }
	local ok, err = pcall(function()
		local req = tern.json.decode(read(data(TEST_IN)) or "{}")
		out.n, out.verb = req.n, req.verb
		if req.verb == "plan" then
			out.result = M.plan(cx, req.choice)
		elseif req.verb == "apply" then
			M.set_up_now() -- as M.apply: a person's choice sets the plugin up
			out.result = apply(cx, req.choice, req.halt)
		elseif req.verb == "back" then
			-- the test may seed picked vitals rows first, as a person's pick does (set up first),
			-- and reads the store's rows after
			if type(req.rows) == "table" then
				M.set_up_now()
				tern.kv.set(ROWS_KEY, array(req.rows))
			end
			local writes = type(req.then_writes) == "table" and req.then_writes or nil
			out.result = M.back(cx, writes and function(c) c.settings:set_many(writes) end or nil)
			out.rows = tern.kv.get(ROWS_KEY)
		elseif req.verb == "status" then
			out.result = M.status(cx)
		elseif req.verb == "tern_writes" then
			-- A setting changed through Tern's own writer, as a person's change in Tern's
			-- settings page is; the test also uses it so its first copy is a file Tern wrote.
			out.result = cx.settings:set_many(req.values)
		else
			error("unknown verb " .. tostring(req.verb))
		end
	end)
	if not ok then out.err = tostring(err) end
	pcall(tern.fs.write, data(TEST_OUT), tern.json.encode(out, true) .. "\n")
end

-- A theme wait lives in the timers of the window that started it, and beats into BEAT while it
-- runs (see BEAT_TICKS). At window start, a record whose wait still reads "waiting":
--   its beat (the newer of the beat file's and the record's) is missing or older than STALE_S:
--     no window runs it, as when Tern closed during the wait, so it ends as given up, each
--     pending setting failed with its reason;
--   its beat is younger, or the beat file does not read whole: another window may be running
--     it, so it is looked at once more after LOOK_MS, and ends the same way only if it still
--     waits and the beat file's text has not changed.
-- Before those rules: a beat that names another window than this one is that window's wait.
-- Tern runs a window's timers only after the window draws, and a window behind another may
-- draw nothing for many seconds (measured on Linux and the Mac, 7 Dec 2026), so a still beat
-- alone never proves a wait dead. The wait is left to that window while Tern's client list
-- (`tern inspect --json`) shows it open, or cannot be read; the beat rules run only once the
-- list shows that window gone. A beat naming this window's own key (the window that ran the
-- wait has gone and this one took its key, as a restart does) or no window goes straight to
-- the beat rules.
local function waiting_record()
	local rec = load_record()
	if not rec or rec.state == "back" or type(rec.wait) ~= "table" or rec.wait.state ~= "waiting" then
		return nil
	end
	return rec
end

local function give_up_stale(rec)
	local ids = type(rec.wait.pending) == "table" and rec.wait.pending or {}
	local why = {}
	for _, id in ipairs(ids) do
		why[id] = "Tern was closed before it listed the theme file, so this setting was not made."
	end
	end_wait({ state = "gave_up", pending = array(), failed = array(ids), why = why })
	return #ids
end

-- The window key the beat file names (the window running the wait), or nil.
local function beat_window(text)
	local ok, v = pcall(tern.json.decode, text or "")
	local key = ok and type(v) == "table" and v.window or nil
	return type(key) == "string" and key or nil
end

-- Whether a Tern window with window key `key` is open now, by Tern's own client list
-- (`tern inspect --json`): done(true), done(false), or done(nil) when the list cannot be read.
local function window_open(key, done)
	local exe = tern.getenv("TERN_EXE")
	local ok = pcall(tern.process.run, { (exe and exe ~= "") and exe or "tern", "inspect", "--json" },
		{ timeout_ms = INSPECT_MS }, function(res)
			local okj, v = pcall(tern.json.decode, res.stdout or "")
			if res.status ~= 0 or not okj or type(v) ~= "table" or type(v.clients) ~= "table" then
				done(nil)
				return
			end
			for _, c in ipairs(v.clients) do
				if type(c) == "table" and c.kind == "window" and c.window == key then
					done(true)
					return
				end
			end
			done(false)
		end)
	if not ok then done(nil) end
end

local stale_check

-- A beat naming another window: that window's timers may simply not be running (Tern runs a
-- window's timers only after it draws, and a window behind another may not draw), so the wait is
-- left to it while Tern lists that window open, or while the list cannot be read; only a wait
-- whose window is gone goes on to the beat rules. `then_fn` runs those rules.
local function unless_open(key, then_fn)
	window_open(key, function(open)
		if open == false then
			then_fn()
		else
			log("the wait runs in window " .. (key == "" and "1" or key) .. ", which "
				.. (open and "is still open" or "Tern's list could not confirm closed")
				.. ": left to it")
		end
	end)
end

local function end_stale_wait()
	local rec = waiting_record()
	if not rec then return end
	local text = read_beat()
	if beat_window(text) then
		-- this window's own key comes with a window cx: decide in a timer's call
		tern.timer(0, function(tcx)
			pcall(function()
				local ok, own = pcall(function() return tcx:window_key() end)
				local key = beat_window(read_beat())
				if key and ok and key ~= own then
					unless_open(key, function() pcall(stale_check) end)
				else
					stale_check()
				end
			end)
		end)
		return
	end
	stale_check()
end

stale_check = function()
	local rec = waiting_record()
	if not rec then return end
	local text, file_beat, torn = read_beat()
	local beat = tonumber(rec.wait.beat)
	if file_beat and (beat == nil or file_beat > beat) then beat = file_beat end
	if not torn and (beat == nil or os.time() - beat > STALE_S) then
		local n = give_up_stale(rec)
		log("a wait left on waiting at window start, its beat "
			.. (beat and (os.time() - beat) .. " s old" or "missing") .. ": gave up " .. n .. " settings")
		return
	end
	log("a wait with a " .. (torn and "beat file cut short" or "fresh beat") .. " at window start:"
		.. " looking again in " .. LOOK_MS .. " ms")
	local started = tonumber(rec.wait.beat)
	tern.timer(LOOK_MS, function(_tcx)
		pcall(function()
			local again = waiting_record()
			local now_text = read_beat()
			if not again then
				log("looked again: the wait has ended")
			elseif now_text ~= text or tonumber(again.wait.beat) ~= started then
				log("looked again: the beat moved, the wait runs on in another window")
			else
				log("looked again: the beat did not move: gave up " .. give_up_stale(again) .. " settings")
			end
		end)
	end)
end

function M.window(_ctx)
	pcall(end_stale_wait)
	if not tern.fs.exists(data(TEST_MARK)) then return end
	tern.command({ id = "record-test", title = "Record test", icon = "puzzle",
		available = function(_cx) return false end,
		run = function(cx) run_test(cx) end })
	pcall(tern.fs.write, data("record-test-ready.json"),
		tern.json.encode({ ready = true, at = os.time() }) .. "\n")
end

return M
