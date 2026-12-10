-- AI Event Rings: the rings tab. Loaded by window.luau and host.luau as require("./rings"); each
-- half calls its own setup with the entry file's ctx:
--   ctx = { data = tern.plugin.data, paths = { python = <a Python> } or nil, rings = this,
--           vitals = vitals or nil }
--
-- Host half: the "rings" block (kind ai-event-rings.rings), a tab of its own: one SVG of the
-- rings, their key and the ridges, the stream as text, the calls per minute and the pane-by-time
-- grid as two small SVGs, and the vitals box vitals.luau fills.
-- Everything comes from the calls file <data>/calls.jsonl and the born record <data>/born.json:
-- a start line ("phase": "start") when a call begins, an end line ("phase": "end", with "ok" and
-- "secs") when it ends, joined by "id" (a shell pane's by pane plus order), a "calls-off" line
-- when a chat stops, and lines with no phase, which read as ends with ok true. A partial last
-- line is skipped; a line older than an hour is left out. The rings are ordered by born, the
-- oldest outside. The block draws again only when something happens: a push (`tern send <the
-- rings block> keys t`, or the window's tick command as a block event), a shell command starting
-- or finishing, a pane closing, the vitals asking (M.render), or the moment the oldest call turns
-- an hour old. No timer runs while nothing happens.
-- The parts that run a Python (the shell's lines, the kept panes' listing, the colors kept across
-- a restart, the tab put back after the plugin is turned off and on) run only when ctx.paths names
-- one and the helpers ship beside this file; without them the tab reads the calls file only.
-- The traces: a fresh start line flies a streak to its call's tick, a fresh end line the beam,
-- the red sparks of a failed call and the ribbon to the list's top line, each drawn by
-- traces.luau on one layer over the whole tab (the fly blob) and moved by traces.css; one host
-- timer draws again at the moment each trace's work is done, never per frame.
--
-- Window half: the palette command that opens the rings tab, or brings it to the front.
local tern = tern or require("tern")

local M = {}

local f = string.format
local floor, min, max, abs = math.floor, math.min, math.max, math.abs
local sin, cos, pi = math.sin, math.cos, math.pi

local BLOCK = "rings"
local KIND = "ai-event-rings.rings"
local HOUR = 3600
local RUN_S = 600 -- a start with no end stops running after 10 minutes
local SLOTS = 12 -- the band holds twelve rings at full spacing; more rings share it, thinner
local TICK_KINDS = { claude = true, codex = true, shell = true }
local CHAT_KINDS = { claude = true, codex = true, ["codex-tokens"] = true } -- a chat program's lines
-- The motion's numbers: the streak lands on its tick 450 ms after the start; the row is lit for
-- 900 ms after it lands. The ribbon's 120 ms after the end is inside traces.ribbon (its age counts
-- from the end).
local IN_MS, LIT_MS = 450, 900
-- A line flies only when the host reads it within FRESH_S of its own `t` (os.time is whole
-- seconds): a push follows its line at once, so an older line (a host loaded again, the hour's
-- file read again after its trim, a tab opened later) draws where it lands and flies nothing.
local FRESH_S = 1
-- The fly blob stays under Tern's 256 KiB a blob
local FLY_CAP = 250 * 1024

-- The rings' colors: orange, amber and sand by their number; white a call that runs; red a
-- failed call alone.
local RING_RGB = { { 255, 106, 61 }, { 255, 178, 92 }, { 230, 210, 184 } }
local RUN_RGB = "255,255,255"
local FAIL_RGB = "255,72,92"
local RIDGE_RGB = { "154,123,255", "58,160,255", "63,214,168", "255,178,92", "255,106,61" }
local GRAY = "150,146,142" -- the "others" ridge
local GRAY_BASE = "rgb(22,21,23)" -- the solid base under the gray ridge
local DIM = "118,108,104" -- the quiet texture
local PLATE = "#141416" -- the ring number plates (theme --ansi0)
local PLATE_INK = "#ecebea"
-- Every font list ends with the plain fixed-width family, so a machine without the first draws
-- in its own fixed-width font.
local MONO = "JetBrains Mono, monospace"

-- The cell, held here alone: Tern tells a block its size in cells only, so every size below that
-- is reckoned from the block's cells comes from the cell of Tern's own font at its own
-- `font_size` (Tern's settings, read at each draw): a cell's width and height per px of that
-- size, measured on a spare (7.85 by 16.33 CSS px at 13 px). A character of a fixed-width font
-- at size px is px * CHAR_EM wide, and the vitals box is handed CHAR_EM with its box.
local CELL_W_PER_PX, CELL_H_PER_PX = 7.85 / 13, 16.33 / 13
local CHAR_EM = CELL_W_PER_PX
local FONT_PX_DEFAULT = 13 -- Tern's own font_size when nothing else is known
-- The layout's width classes in CSS px: the desk from about 1000 px, the open phone below it,
-- the folded phone below about 560 px.
local DESK_MIN_PX, FOLD_BELOW_PX = 128 * 7.85, 72 * 7.85

-- The header: its public words, or the two lines of <data>/private.json when that file is there
-- ({ "header": "...", "line": "..." }), read once when the host half loads.
local HEADER, HEADER_LINE = "AI EVENT RINGS", "CONNECTED"
local HEADER_CHARS = 40
-- The line the tab shows until the live parts are set up (the store's `parts` key holds
-- rings = true once they are).
local SETUP_LINE = "No live events yet: set up the live parts on the setup page"
	.. " (Tern's command list, then AI Event Rings: Open setup)."
-- The lines in its place when the check of this machine (doctor.json in the data folder) names
-- something missing. With no Python the check cannot look for Claude Code or Codex (it writes
-- null for each, "cannot tell"), so that line names Python only. With a Python and neither agent
-- found, the other names them; an agent is found by its folder too, which it makes when it is
-- first opened. Either way the step is to install what is missing, then press "Check again" on the
-- setup page's Live parts (the button stands only there), which runs the check again.
local NO_PYTHON_LINE = "No live events: no Python was found on this machine, and the rings need it."
	.. " Install Python, then press Check again on the setup page's Live parts"
	.. " (Tern's command list, then AI Event Rings: Open setup)."
local NO_AGENTS_LINE = "No live events: no Claude Code or Codex was found on this machine."
	.. " Install one and open it once, then press Check again on the setup page's Live parts"
	.. " (Tern's command list, then AI Event Rings: Open setup)."
-- A call's words are kept as plain words, at most this long; each place that shows them cuts
-- them again to fit.
local WORDS_MAX = 200
-- What the tab says when it cannot draw; the reason goes to rings-log.txt only. The window half's
-- own lines (putting the tab back after the plugin is turned on again, opening it) are in
-- rings-window-log.txt beside it, so a report holds both.
local DRAW_FAILED = "The rings tab could not draw. The reason is in rings-log.txt in the plugin's data folder."
	.. " To report it, send that file and rings-window-log.txt beside it."

-- ---------------------------------------------------------------- the model

local S = {
	ctx = nil,
	calls = nil, -- path of the calls file
	recs = {}, -- the hour's lines, oldest first
	offset = 0, -- bytes of the file read so far, up to its last newline
	first = nil, -- the file's first line, to know a rewrite
	aged = {}, -- per pane: tick lines that turned an hour old since this VM started
	seq = 0, -- lines read since this VM started
	born = {}, -- pane id -> its born time, from <data>/born.json
	writes = {}, -- the shell's lines waiting for helpers/append.py, in order (one at a time)
	writing = false,
	age_timer = nil,
	pane_timer = nil,
	pane_key = nil,
	kept = {}, -- pane id -> true: open, its program ended, so not in tern.pane.list
	listing = false, -- a `tern ls --json` for the kept panes is running
	relist = false, -- another was asked for while it ran
	kept_ticks = 0, -- pane watches since the last listing while a pane is kept
	live = nil, -- the live set at the last pane watch
	blocks = {}, -- pane id -> BlockCx of each open rings block
	blobs = {}, -- pane id -> { [slot] = { text, id } }
	model = nil,
	log = {},
	-- the file `log` writes: rings-log.txt in the host half, rings-window-log.txt in the window
	-- half. The halves are separate VMs, each with its own `log` list, so each keeps its own file.
	log_path = nil,
	-- the traces in flight, oldest first: { kind, key (its call's), pane,
	-- seed, failed, born (tern.now() ms when its line was read), delay (ms) }
	fly = {},
	flown = {}, -- "<what>|<call key>" -> the line's t: each line's traces start once
	lit = {}, -- call key -> the ms its streak lands: a call that runs is not white before it
	hold = {}, -- call key -> true: its row waits for its ribbon to land
	landed = {}, -- call key -> the ms its ribbon landed: its row is lit for LIT_MS
	fly_timer = nil,
	read_once = false, -- the host's first read of the calls file is done (it flies nothing)
	-- the close glide: the last drawn rings' places { slots = pane -> number, count }, and
	-- the glide a close started { at (tern.now() ms), from = pane -> its number before, count }
	order = nil,
	glide = nil,
	-- each session's color: pane id -> its hue 1 to 3, given the first time its ring appears, in
	-- born order, from a counter that runs on; kept while its pane is open, so a ring moving out
	-- keeps its color
	hue = {},
	hues_given = 0,
	hues_read = false, -- <data>/hues.json read at this host's first refresh
	hue_dirty = false, -- the hues changed since the last write of hues.json
	hue_writing = false,
	listed = false, -- this host has had a pane listing that really answered (took_listing)
	header = nil, -- { header, line } from private.json, or nil for the public header
	font_px = nil, -- Tern's own font_size at the last draw
	font_from = nil, -- where it was read: "settings", "store", "open" or "default"
	open_font = {}, -- pane id -> the font_size the window half handed the block at its open
	cell_said = nil, -- the last layout line written to the log
}

local function log(text)
	table.insert(S.log, os.date("!%H:%M:%S") .. " " .. text)
	if #S.log > 120 then table.remove(S.log, 1) end
	if S.log_path then
		pcall(tern.fs.write, S.log_path, table.concat(S.log, "\n") .. "\n")
	end
end

-- Tern's own font_size: from the block's settings when the host half can read them (a host
-- block's cx.settings is nil), else the value the window half keeps in the store (FONT_KEY) from
-- its own settings, else the number the window half handed the block when it opened it (its open
-- arguments, S.open_font by pane; the store is written only once the plugin is set up), else
-- Tern's default.
local FONT_KEY = "font_size"
local function sized(v)
	v = tonumber(v)
	return v and v >= 6 and v <= 72 and v or nil
end
local function font_px_of(cx)
	local ok, v = pcall(function() return cx.settings:get("font_size") end)
	v = ok and sized(v) or nil
	if v then return v, "settings" end
	local okk, kept = pcall(tern.kv.get, FONT_KEY)
	kept = okk and sized(kept) or nil
	if kept then return kept, "store" end
	local opened = sized(S.open_font[tostring(cx.pane)])
	if opened then return opened, "open" end
	return FONT_PX_DEFAULT, "default"
end

-- The block's open arguments reach init only as a list of strings (a named table arrives
-- empty, measured on all three systems, 8 Dec 2026): the window half passes "font_size=<n>".
local function open_font_of(args)
	if type(args) ~= "table" then return nil end
	for _, a in ipairs(args) do
		local n = type(a) == "string" and string.match(a, "^font_size=([%d%.]+)$") or nil
		if n then return sized(n) end
	end
	return nil
end

-- The cell in CSS px at the last draw's font_size.
local function cell()
	local px = S.font_px or FONT_PX_DEFAULT
	return px * CELL_W_PER_PX, px * CELL_H_PER_PX
end

-- The block's size in CSS px, from its cells and the cell.
local function block_px(cx)
	local cw, ch = cell()
	return (tonumber(cx.cols) or 200) * cw, (tonumber(cx.rows) or 45) * ch
end

local function is_phone(cx) return (block_px(cx)) < DESK_MIN_PX end
local function is_fold(cx) return (block_px(cx)) < FOLD_BELOW_PX end

-- The traces: plain functions that return each trace's SVG, already age_ms into its flight;
-- traces.css holds their keyframes. Loaded as the siblings load, under pcall: with no traces
-- module the tab draws with no motion (each tick lights and each row lands at once).
local okt, got_traces = pcall(require, "./traces")
local traces = (okt and type(got_traces) == "table") and got_traces or nil
if not traces then log("traces did not load: " .. tostring(got_traces)) end

local function str(v)
	if v == nil or v == tern.json.null then return nil end
	if type(v) == "string" then return v ~= "" and v or nil end
	if type(v) == "number" then
		if v == floor(v) then return f("%d", v) end
		return tostring(v)
	end
	return nil
end

local function num(v)
	if type(v) == "number" and v == v then return v end
	return nil
end

-- A call's words as plain words: every run of spaces, tabs, line breaks and other control
-- characters becomes one space, and the words stop at WORDS_MAX characters. Markup stays as its
-- own characters: each drawing escapes it, and the list shows it as text.
local function words(v)
	local s = str(v)
	if not s then return nil end
	s = string.gsub(s, "[%c%s]+", " ")
	s = string.gsub(string.gsub(s, "^ ", ""), " $", "")
	if s == "" then return nil end
	if not utf8.len(s) then s = string.gsub(s, "[\128-\255]", "?") end
	if (utf8.len(s) or #s) > WORDS_MAX then
		s = string.sub(s, 1, (utf8.offset(s, WORDS_MAX + 1) or (#s + 1)) - 1)
	end
	return s
end

local function parse_line(line, n)
	if line == "" then return nil end
	local ok, c = pcall(tern.json.decode, line)
	if not ok or type(c) ~= "table" then return nil end
	local t, pane, kind = num(c.t), str(c.pane), str(c.kind)
	if not t or not pane or not kind then return nil end
	-- a chat stopped: its pane's starts with no end stop running
	if kind == "calls-off" then return { t = t, pane = pane, kind = kind, n = n } end
	-- frame lines ({"kind": "frame", "frame": "on"|"off"}) are not calls
	if kind ~= "codex-tokens" and not TICK_KINDS[kind] then return nil end
	-- a tick line may carry "count", a whole number 1 to 99 (1 when absent)
	local count = num(c.count)
	count = (count and count == floor(count) and count >= 1 and count <= 99) and count or 1
	-- a start line, or an end line; a line with no phase reads as an end with ok true
	local phase = str(c.phase)
	return {
		t = t, pane = pane, kind = kind, n = n, count = count,
		tab = words(c.tab), tabid = str(c.tabid), title = words(c.title), project = words(c.project),
		tokens = max(0, num(c.tokens) or 0),
		tool = words(c.tool), arg = words(c.arg),
		phase = phase == "start" and "start" or "end", phased = phase ~= nil,
		id = str(c.id), ok = c.ok ~= false, secs = num(c.secs), agent = c.agent == true,
	}
end

-- The born record: pane id -> the time its pane's first line was written.
-- No file, or one that is not an object, is an empty record: each ring then counts from its
-- pane's first line in the hour.
local function read_born()
	local born = {}
	if not S.ctx or not S.ctx.data then return born end
	local ok, raw = pcall(tern.fs.read, S.ctx.data .. "/born.json", 1024 * 1024)
	if not ok or type(raw) ~= "string" then return born end
	local okd, d = pcall(tern.json.decode, raw)
	if not okd or type(d) ~= "table" then return born end
	for pane, e in pairs(d) do
		local b = type(e) == "table" and num(e.born) or nil
		if b then born[tostring(pane)] = b end
	end
	return born
end

-- The hue record, <data>/hues.json: { "given": the counter, "panes": { pane id: its hue 1 to 3 } }
-- (each session keeps its color across a restart and a plugin reload). Kept beside born.json and
-- written its way: the whole record made, written to a temp file and put in place with
-- os.replace, by the Python ctx.paths names, so a reader never sees half a file. Only this
-- host writes it, one write at a time. No file, or a broken one, gives the hues out again in open
-- order; a pane that is gone drops out at the next write.
local HUES_PY = table.concat({
	"import json, os, sys",
	"path = sys.argv[1]",
	"doc = json.loads(sys.stdin.read())",
	"tmp = path + '.tmp'",
	"with open(tmp, 'w', encoding='ascii') as fh: json.dump(doc, fh)",
	"os.replace(tmp, path)",
}, "\n")

local function read_hues()
	S.hue, S.hues_given = {}, 0
	if not S.ctx or not S.ctx.data then return end
	local ok, raw = pcall(tern.fs.read, S.ctx.data .. "/hues.json", 1024 * 1024)
	if not ok or type(raw) ~= "string" then return end
	local okd, d = pcall(tern.json.decode, raw)
	if not okd or type(d) ~= "table" or type(d.panes) ~= "table" or not num(d.given) then return end
	for pane, h in pairs(d.panes) do
		local hue = num(h)
		if hue == 1 or hue == 2 or hue == 3 then S.hue[tostring(pane)] = hue end
	end
	S.hues_given = max(0, floor(num(d.given)))
end

local function save_hues()
	local paths = S.ctx and S.ctx.paths
	-- never before the record was read: a write then would put back hues it had not seen
	if not S.hue_dirty or not S.hues_read or not S.ctx or not S.ctx.data or not paths
		or type(paths.python) ~= "string" then
		return
	end
	if S.hue_writing then return end
	S.hue_dirty, S.hue_writing = false, true
	local panes = {}
	for pane, h in pairs(S.hue) do panes[pane] = h end
	local doc = tern.json.encode({ given = S.hues_given, panes = panes })
	local argv = { paths.python, "-I", "-B", "-c", HUES_PY, S.ctx.data .. "/hues.json" }
	local ok, err = pcall(tern.process.run, argv, { stdin = doc, timeout_ms = 10000 }, function(res)
		S.hue_writing = false
		if res.status ~= 0 then log("hues.json not written: " .. tostring(res.stderr)) end
		save_hues()
	end)
	if not ok then
		S.hue_writing = false
		log("hues.json write did not start: " .. tostring(err))
	end
end

-- Reads what the calls file gained since the last read; a rewritten file (the hour trimmed) is
-- read again from its start. Only whole lines count: a partial last line waits for its newline.
-- Gives back the lines this read gained, oldest first (the traces start from them).
local function read_calls()
	local gained = {}
	if not S.calls then return gained end
	local ok, raw = pcall(tern.fs.read, S.calls, 64 * 1024 * 1024)
	if not ok or type(raw) ~= "string" then
		S.recs, S.offset, S.first = {}, 0, nil
		return gained
	end
	local nl = string.find(raw, "\n", 1, true)
	local first = nl and string.sub(raw, 1, nl - 1) or nil
	if #raw < S.offset or first ~= S.first then
		S.recs, S.offset = {}, 0
	end
	S.first = first
	local at = S.offset + 1
	while true do
		local e = string.find(raw, "\n", at, true)
		if not e then break end
		local line = string.gsub(string.sub(raw, at, e - 1), "\r$", "")
		S.seq = S.seq + 1
		local rec = parse_line(line, S.seq)
		if rec then
			table.insert(S.recs, rec)
			table.insert(gained, rec)
		end
		at = e + 1
	end
	S.offset = at - 1
	return gained
end

-- Leaves out the lines older than an hour; a tick line that ages keeps its ring's head in place.
local function age_out(now)
	local keep = {}
	for _, r in ipairs(S.recs) do
		if r.t >= now - HOUR then
			table.insert(keep, r)
		elseif TICK_KINDS[r.kind] and r.phase == "end" then
			S.aged[r.pane] = (S.aged[r.pane] or 0) + r.count
		end
	end
	S.recs = keep
end

-- The panes with a live program, from the host's own tern.pane.list. A pane whose program has
-- ended but which stays open (a tab started as `tern new tab --keep-open -- <program>`) is not
-- in it (the pane leaves the list at its program's end while `tern ls` still lists its block),
-- so the open set adds S.kept, below.
local function live_panes()
	local ok, list = pcall(tern.pane.list)
	if not ok or type(list) ~= "table" then return nil end
	local live = {}
	for _, p in ipairs(list) do
		if p.pane ~= nil then live[tostring(p.pane)] = true end
	end
	return live
end

local function set_key(set)
	local keys = {}
	for k in pairs(set) do table.insert(keys, k) end
	table.sort(keys)
	return table.concat(keys, ",")
end

local list_kept -- forward: Tern's listing of the open panes, below

-- The open panes: the live ones and the kept ones (open, program ended). Every look at the live
-- set first folds the panes that left it since the last look into the kept ones, and asks Tern's
-- listing: a pane that left is open until the listing says it closed, and once a listing has
-- said so no older look can put it back. So a ring that goes never comes back, even when a draw
-- falls between a pane's close and the 2 s pane watch.
local function open_panes()
	local live = live_panes()
	if not live then return nil end
	local paths = S.ctx and S.ctx.paths
	local left = false
	if S.live and paths and type(paths.python) == "string" then
		for id in pairs(S.live) do
			if not live[id] and not S.kept[id] then S.kept[id], left = true, true end
		end
	end
	S.pane_key, S.live = set_key(live), live
	if left then list_kept() end
	local open = {}
	for id in pairs(live) do open[id] = true end
	for id in pairs(S.kept) do open[id] = true end
	return open
end

local function debug_on()
	return S.ctx and S.ctx.data and tern.fs.exists(S.ctx.data .. "/rings-debug")
end

local function name_of(r)
	-- the Tern tab's name, then the chat's own title
	if r.tab and r.title and r.title ~= r.tab then return r.tab .. " · " .. r.title end
	return r.tab or r.title or ("pane " .. r.pane)
end

-- One tab's key, for the ridges and the header's tab count. A tab with no name of its own is
-- still one tab: Tern lists it with an id and shows its pane's title on it. So: the line's own
-- tab id; else its pane's newest tab id (a line with no tab id, or a shell line, joins the tab
-- its pane is in now); else the tab's name, which joins the id of a tab that carries the same
-- name. nil when the line and its pane name no tab at all.
local function tab_key(r, tabs)
	local id = r.tabid or tabs.pane_id[r.pane]
	if id then return "#" .. id end
	local name = r.tab or (tabs.tabbed[r.pane] and tabs.tabbed[r.pane].tab)
	if not name then return nil end
	return tabs.id_of_name[name] and ("#" .. tabs.id_of_name[name]) or name
end

local function ridge_key(r, tabs)
	-- each ridge is one Tern tab; a line with no tab at all (a line written after a pane listing
	-- that was cut short) falls to its project
	return tab_key(r, tabs) or r.project or "other"
end

-- A ridge's name: its tab's own name, else the title Tern shows on a tab with no name (the
-- newest title among its panes' lines), else the key itself (a tab's name, a project, "other").
local function ridge_name(k, tabs)
	if tabs.label[k] then return tabs.label[k] end
	-- a tab with no name whose lines carry no title: never its id on the screen
	return string.sub(k, 1, 1) == "#" and "tab" or k
end

local function pair_name(pane, tab, title)
	-- the tab first, then the title, from the lines that carry each
	return name_of({ pane = pane, tab = tab, title = title })
end

local KIND_WORD = { claude = "Claude", codex = "Codex", shell = "Run" }

-- The age words: "40 s", "9 m", "3 h 41 m"
local function age_words(secs)
	local s = max(0, floor(secs))
	local m = floor(s / 60)
	if m < 1 then return f("%d s", s) end
	if m >= 60 then return f("%d h %02d m", floor(m / 60), m % 60) end
	return f("%d m", m)
end

-- One call: a start joined to its end by id (a shell pane's by pane plus order), or an end
-- alone (a line with no phase, or one whose start left the hour). state is "run",
-- "done" or "fail"; n is its place in the file (its start's), so a ring's ticks keep the order
-- the calls began in.
-- A call's key, from the line that made it (its start's, else its end's): its pane and its id, or
-- its time for a shell pane's line, which has none. A call's traces, its tick's place and its row
-- are joined by it across redraws.
local function call_key(r)
	return r.pane .. "|" .. (r.id or f("%.3f", r.t))
end

local function new_call(r, state)
	return { state = state, n = r.n, t = r.t, pane = r.pane, kind = r.kind, count = 1,
		tool = r.tool, arg = r.arg, start = (r.phase == "start") and r or nil, key = call_key(r),
		id = r.id }
end

-- Whether a call's streak is still on its way to its tick (a call that runs is white only once
-- its streak lands; a done or failed tick takes its color at the end).
local function unlit(c)
	local at = S.lit[c.key]
	return c.state == "run" and at ~= nil and at > tern.now()
end

local function build_model(now)
	local open = open_panes()
	local panes, order = {}, {}
	local ridges, ridge_order = {}, {}
	local calls_hour, tokens_hour = 0, 0
	local stream = {}
	-- each pane's newest line in the hour with a tab or a title: a ring is named from it, never
	-- from one unnamed line; `pane <n>` only when no line of the pane carries a name; and each
	-- pane's newest line with a tab, so a line with a title and no tab never drops the tab's name
	local named, tabbed = {}, {}
	-- each pane's newest line of a chat program (claude, codex or codex-tokens): a shell start at
	-- or before it was that program's launch (below)
	local chat_t = {}
	for _, r in ipairs(S.recs) do
		if r.kind ~= "calls-off" then
			if r.tab or r.title then named[r.pane] = r end
			if r.tab then tabbed[r.pane] = r end
		end
		if CHAT_KINDS[r.kind] then chat_t[r.pane] = max(chat_t[r.pane] or r.t, r.t) end
	end
	-- the tabs (tab_key): each pane's newest tab id, each tab id's newest name or title, and the
	-- id of each tab name. The lines are in the file's order, so a later line wins.
	local tabs = { tabbed = tabbed, pane_id = {}, id_of_name = {}, label = {} }
	for _, r in ipairs(S.recs) do
		if r.kind ~= "calls-off" and r.tabid then tabs.pane_id[r.pane] = r.tabid end
	end
	for _, r in ipairs(S.recs) do
		local id = r.kind ~= "calls-off" and (r.tabid or tabs.pane_id[r.pane])
		if id then
			if r.tab then
				tabs.id_of_name[r.tab] = id
				tabs.label["#" .. id] = r.tab
			elseif r.tabid and r.title then
				-- a line that carries its tab's id and no name: the tab has no name now
				tabs.label["#" .. id] = r.title
			end
		end
	end
	local waiting = {} -- "<pane>|<id>" -> a call that runs, until its end line
	local ended = {} -- "<pane>|<id>" -> a call an end made with no start, until a late start
	local shell_q = {} -- pane -> a shell pane's starts with no end yet, oldest first
	local off_n = {} -- pane -> the newest calls-off line's place in the file
	local call_of = {} -- a start or end line -> its call (the traces start from the lines)
	for _, r in ipairs(S.recs) do
		if r.kind == "calls-off" then
			off_n[r.pane] = r.n
		else
			tokens_hour = tokens_hour + r.tokens
			if r.tokens > 0 then
				local k = ridge_key(r, tabs)
				if not ridges[k] then
					ridges[k] = { name = k, tokens = 0, first = r.t }
					table.insert(ridge_order, k)
				end
				ridges[k].tokens = ridges[k].tokens + r.tokens
			end
		end
		if TICK_KINDS[r.kind] then
			local p = panes[r.pane]
			if not p then
				p = { pane = r.pane, calls = 0, first = r.t, times = {}, items = {}, running = {},
					lines = 0 }
				panes[r.pane] = p
				table.insert(order, r.pane)
			end
			p.lines = p.lines + 1
			p.first = min(p.first, r.t)
			p.last = r
			p.tab = r.tab or p.tab
			local late = r.phase == "start" and r.id and ended[r.pane .. "|" .. r.id]
			if late then
				-- a start line written after its end (two writers raced on the file): it joins the
				-- call its end finished, which stays done or failed, at its end's place; no second
				-- call, no white tick, no label
				call_of[r] = late
				ended[r.pane .. "|" .. r.id] = nil
			elseif r.phase == "start" then
				local c = new_call(r, "run")
				call_of[r] = c
				table.insert(p.items, c)
				if r.id then
					waiting[r.pane .. "|" .. r.id] = c
				elseif r.kind == "shell" then
					shell_q[r.pane] = shell_q[r.pane] or {}
					table.insert(shell_q[r.pane], c)
				end
			else
				-- an end: the start it joins, else a call of its own (an old line, or a start that
				-- left the hour)
				local c = nil
				if r.id then
					c = waiting[r.pane .. "|" .. r.id]
					waiting[r.pane .. "|" .. r.id] = nil
				elseif r.kind == "shell" and r.phased and shell_q[r.pane] and #shell_q[r.pane] > 0 then
					c = table.remove(shell_q[r.pane], 1)
				end
				if not c then
					c = new_call(r, "done")
					c.count = r.count
					table.insert(p.items, c)
					if r.id then ended[r.pane .. "|" .. r.id] = c end
				end
				call_of[r] = c
				c.state = r.ok and "done" or "fail"
				c.endr, c.end_t, c.secs = r, r.t, r.secs
				c.tool, c.arg = c.tool or r.tool, c.arg or r.arg
				-- a start line counts no call: the hour's count and the ridges count ends
				calls_hour = calls_hour + c.count
				p.calls = p.calls + c.count
				for _ = 1, c.count do table.insert(p.times, r.t) end
				table.insert(stream, c)
			end
		end
	end
	-- a start with no end stops running, with no list line, at its pane's calls-off line or after
	-- 10 minutes; a helper's start (agent) only after 10 minutes; a shell pane's start only at its
	-- end, its pane closing or the hour. A stopped call draws no tick.
	-- A shell start with a chat program's line in its pane at or after it was that program's own
	-- launch (`claude`, `codex`, a runner): the pane is a chat pane, the start stops there and
	-- counts as no line of the pane, so a pane with only tokens lines after its launch has no ring
	-- (its end is never written once the pane holds a chat line, so it would run until the hour).
	-- Its line can land after the chat's first line (the append runs on its own), so it is read by
	-- time, not by place in the file.
	for _, id in ipairs(order) do
		local p = panes[id]
		local keep = {}
		for _, c in ipairs(p.items) do
			local stopped = false
			if c.state == "run" and c.kind ~= "shell" then
				local r = c.start
				stopped = now - r.t > RUN_S or (not r.agent and (off_n[r.pane] or 0) > r.n)
			elseif c.state == "run" and chat_t[c.pane] and chat_t[c.pane] >= c.t then
				stopped = true
				p.lines = p.lines - 1
			end
			if not stopped then
				table.insert(keep, c)
				if c.state == "run" then table.insert(p.running, c) end
			end
		end
		p.items = keep
	end
	-- rings: one per open pane with a line in the hour (a closed pane's ring goes), in the
	-- order of the born record, the oldest outside; a pane the record does not hold counts from
	-- its first line in the hour. A ring's place is read from here, never from how busy it is.
	local rings = {}
	for _, id in ipairs(order) do
		if (open == nil or open[id]) and panes[id].lines > 0 then
			local p = panes[id]
			p.born = S.born[id] or p.first
			table.insert(rings, p)
		end
	end
	table.sort(rings, function(a, b)
		if a.born ~= b.born then return a.born < b.born end
		return a.pane < b.pane
	end)
	local number, hue = {}, {}
	local label = nil
	-- a closed pane gives its hue back to no one: the counter runs on. Only once this host has had
	-- a pane listing that really answered (S.listed, took_listing): at a new Tern's first refreshes
	-- tern.pane.list answers empty, then with a few panes, before the restored ones, and dropping
	-- the hues then would give every color out again, one color on
	if open and S.listed then
		for id in pairs(S.hue) do
			if not open[id] then S.hue[id], S.hue_dirty = nil, true end
		end
	end
	for i, p in ipairs(rings) do
		p.no = i
		local n, t = named[p.pane], tabbed[p.pane]
		p.name = pair_name(p.pane, (n and n.tab) or (t and t.tab), n and n.title)
		if not S.hue[p.pane] then
			S.hue[p.pane] = S.hues_given % 3 + 1
			S.hues_given = S.hues_given + 1
			S.hue_dirty = true
		end
		p.hue = S.hue[p.pane]
		hue[p.pane] = p.hue
		p.rgb = RING_RGB[p.hue]
		p.cls = "lg" .. p.hue
		p.age = age_words(now - p.born)
		p.now = p.running[#p.running]
		number[p.pane] = i
		-- one label, on the newest call that runs across all rings, once its streak has landed
		for _, c in ipairs(p.running) do
			if not unlit(c) and (not label or c.t > label.call.t
				or (c.t == label.call.t and c.n > label.call.n)) then
				label = { call = c, ring = p }
			end
		end
	end
	-- ridges: the five busiest by tokens keep the five colors, the rest join one gray ridge
	local rl = {}
	for _, k in ipairs(ridge_order) do table.insert(rl, ridges[k]) end
	table.sort(rl, function(a, b)
		if a.tokens ~= b.tokens then return a.tokens > b.tokens end
		return a.name < b.name
	end)
	local ridge6 = {}
	for i = 1, min(5, #rl) do
		table.insert(ridge6, { name = ridge_name(rl[i].name, tabs), tokens = rl[i].tokens,
			rgb = RIDGE_RGB[i] })
	end
	if #rl > 5 then
		local sum = 0
		for i = 6, #rl do sum = sum + rl[i].tokens end
		table.insert(ridge6, { name = f("others · %d projects", #rl - 5), tokens = sum, rgb = GRAY,
			gray = true })
	end
	-- the list: finished calls only, the newest on top
	table.sort(stream, function(a, b)
		if a.end_t ~= b.end_t then return a.end_t > b.end_t end
		return a.endr.n > b.endr.n
	end)
	-- the header's tab count: the rings' tabs, each once (tab_key: a tab with no name counts)
	local seen = {}
	local ntabs = 0
	for _, p in ipairs(rings) do
		local k = tab_key({ pane = p.pane, tab = p.tab }, tabs)
		if k and not seen[k] then seen[k] = true ntabs = ntabs + 1 end
	end
	return {
		now = now, anchor = stream[1] and stream[1].end_t or now, rings = rings, number = number, hue = hue,
		ridges = ridge6, stream = stream, calls = calls_hour, tokens = tokens_hour, tabs = ntabs,
		named = named, tabbed = tabbed, label = label, call_of = call_of, open = open,
	}
end

-- ---------------------------------------------------------------- drawing helpers

local function n2(x) return f("%.2f", x) end

local function esc(s)
	s = string.gsub(s, "&", "&amp;")
	s = string.gsub(s, "<", "&lt;")
	s = string.gsub(s, ">", "&gt;")
	s = string.gsub(s, '"', "&quot;")
	return s
end

-- the first n characters (UTF-8), with an ellipsis when cut
local function clip(s, n)
	local len = utf8.len(s) or #s
	if len <= n then return s end
	local cut = utf8.offset(s, max(1, n - 1) + 1) or (#s + 1)
	return string.sub(s, 1, cut - 1) .. "…"
end

local function rng(seed)
	local s = seed
	return function()
		s = (s * 16807) % 2147483647
		return s / 2147483647
	end
end

-- A pane's own seed for its ring's stream (texture and head place), from its id, so a ring keeps
-- them when it moves out. Kept under 2^31 so the stream's products stay exact.
local function pane_seed(pane)
	local s, h = tostring(pane), 0
	for i = 1, #s do h = (h * 31 + string.byte(s, i)) % 2147483647 end
	local seed = (13 + h * 7919) % 2147483647
	return seed == 0 and 1 or seed
end

local function tokens_word(k)
	if k >= 1000 then return f("%dk", floor(k / 1000 + 0.5)) end
	return f("%d", k)
end

-- ---------------------------------------------------------------- the rings SVG (desk and phone)

-- The rings' geometry: the desk (the rings centered, the key under them) and the phone (centered,
-- the ridge key on the rings). Twelve rings or fewer keep the full spacing; more share the same
-- band from the outer edge to the dark middle, each ring thinner.
-- `s` is the CSS px Tern draws a unit of this drawing at (drawing_scales, below): the plates, the
-- label and the tick gap at a plate keep their CSS px size through it.
local function geometry(phone, count, s)
	local g = { s = s or 1 }
	if phone then
		g.W, g.H = 520, 440
		g.maxR = min(g.W / 2 - 22, g.H * 0.44)
		g.minR = g.maxR * 0.26
		g.cx, g.cy = g.W / 2 + 8, g.H * 0.45
		g.sc = 0.55
	else
		-- the rings centered: the key sits under them in its own drawing; the outer radius 412
		g.W, g.H = 1240, 900
		g.maxR = 412
		g.minR = 96
		g.cx, g.cy = g.W / 2, g.H * 0.5
		g.sc = 1
	end
	g.gap12 = (g.maxR - g.minR) / (SLOTS - 1)
	g.gap = (g.maxR - g.minR) / (max(SLOTS, count or 0) - 1)
	g.wid = g.gap * 0.62
	g.phone = phone
	return g
end

local function ridges_svg(add, g, ridge6)
	if #ridge6 == 0 then return end
	local W, H, base, sc = g.W, g.H, g.H * 0.82, g.sc
	local top = ridge6[1].tokens
	local rr = rng(23)
	add("<defs>")
	add(f('<linearGradient id="rkfade" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="%d" y2="0">', W))
	add('<stop offset="0" stop-color="#ffffff" stop-opacity="0"/><stop offset="0.14" stop-color="#ffffff" stop-opacity="1"/>')
	add('<stop offset="0.86" stop-color="#ffffff" stop-opacity="1"/><stop offset="1" stop-color="#ffffff" stop-opacity="0"/>')
	add("</linearGradient>")
	add(f('<mask id="rkmask"><rect x="0" y="0" width="%d" height="%d" fill="url(#rkfade)"/></mask>', W, H))
	local layers = {}
	for i, rd in ipairs(ridge6) do
		local k = i - 1
		local y0 = (-34 + k * 21) * sc
		local amp = (26 + 74 * rd.tokens / max(1, top)) * sc
		local a, endA = 0.24 + k * 0.06, 0
		if rd.gray then a, endA = 0.5, 0.32 end
		local pts = {}
		local x = -10
		while x <= W + 10 do
			table.insert(pts, { x, base + y0 - abs(sin(x / (60 + k * 23) + k)) * amp - rr() * amp * 0.35 })
			x = x + 18
		end
		layers[i] = { pts = pts, y0 = y0, amp = amp, a = a, endA = endA, rd = rd }
		add(f('<linearGradient id="rkrg%d" gradientUnits="userSpaceOnUse" x1="0" y1="%s" x2="0" y2="%d">', i,
			n2(base + y0 - amp), H))
		add(f('<stop offset="0" stop-color="rgb(%s)" stop-opacity="%s"/><stop offset="1" stop-color="rgb(%s)" stop-opacity="%s"/>',
			rd.rgb, tostring(a), rd.rgb, tostring(endA)))
		add("</linearGradient>")
	end
	add("</defs>")
	add('<g class="rk-ridges" mask="url(#rkmask)">')
	for i, L in ipairs(layers) do
		local fill = { "M-10 " .. H }
		local crest = {}
		for j, p in ipairs(L.pts) do
			table.insert(fill, "L" .. f("%.1f %.1f", p[1], p[2]))
			table.insert(crest, (j == 1 and "M" or "L") .. f("%.1f %.1f", p[1], p[2]))
		end
		table.insert(fill, "L" .. (W + 10) .. " " .. H .. "Z")
		local d = table.concat(fill)
		if L.rd.gray then
			-- the gray ridge over a solid base, so nothing behind tints it
			add(f('<path class="rk-ridge-base" d="%s" fill="%s"/>', d, GRAY_BASE))
		end
		add(f('<path class="rk-ridge r%d" d="%s" fill="url(#rkrg%d)"/>', i, d, i))
		add(f('<path class="rk-crest r%d" d="%s" fill="none" stroke="rgb(%s)" stroke-opacity="%s" stroke-width="1.2"/>',
			i, table.concat(crest), L.rd.rgb, tostring(min(1, L.a + 0.35))))
	end
	add("</g>")
end

local function n1(x) return f("%.1f", x) end

-- The streaks out from the outer four rings, each a line fading to nothing. Tern takes an SVG of
-- a few hundred KB at most (a 328 KB one does not mount), so a streak is four pieces of falling
-- opacity instead of a gradient each, and pieces of one look share a path.
local function streaks_svg(add, g, rings)
	local r7 = rng(31)
	local groups, order = {}, {}
	for k = 1, 4 do
		local r = g.maxR - (k - 1) * g.gap
		local r0 = r + g.wid / 2
		local p = rings[k]
		for _ = 1, 70 do
			local a = pi * (1.15 + r7() * 0.7) - pi * 0.5 * ((k - 1) % 2)
			local len = (24 + r7() * (k == 1 and 150 or 70)) * g.sc
			local al = 0.10 + r7() * 0.32
			local lw = 0.6 + r7() * 1.2
			if p then
				local rgb = f("%d,%d,%d", p.rgb[1], p.rgb[2], p.rgb[3])
				local lwq = lw < 1.0 and 0.9 or lw < 1.4 and 1.3 or 1.7
				for i = 0, 3 do
					local op = floor(al * (1 - (i + 0.5) / 4) * 50 + 0.5) / 50
					if op > 0 then
						local key = rgb .. "|" .. op .. "|" .. lwq
						if not groups[key] then
							groups[key] = { rgb = rgb, op = op, lw = lwq, d = {} }
							table.insert(order, key)
						end
						local q0, q1 = r0 + len * i / 4, r0 + len * (i + 1) / 4
						table.insert(groups[key].d, "M" .. n1(g.cx + cos(a) * q0) .. " " .. n1(g.cy + sin(a) * q0)
							.. "L" .. n1(g.cx + cos(a) * q1) .. " " .. n1(g.cy + sin(a) * q1))
					end
				end
			end
		end
	end
	if #order == 0 then return end
	add('<g class="rk-streaks" fill="none">')
	for _, key in ipairs(order) do
		local s = groups[key]
		add(f('<path d="%s" stroke="rgb(%s)" stroke-opacity="%s" stroke-width="%s"/>', table.concat(s.d), s.rgb,
			tostring(s.op), tostring(s.lw)))
	end
	add("</g>")
end

-- One circle drawing many ticks: the intervals {s0, s1} along the ring (lengths from 3 o'clock,
-- clockwise, as a circle's stroke runs) become its stroke-dasharray.
local function dash_circle(add, g, r, ivs, cls, rgb, op, lw)
	if #ivs == 0 then return end
	local C = 2 * pi * r
	local flat = {}
	for _, iv in ipairs(ivs) do
		local s0 = iv[1] % C
		local s1 = s0 + (iv[2] - iv[1])
		if s1 > C then
			table.insert(flat, { s0, C })
			table.insert(flat, { 0, s1 - C })
		else
			table.insert(flat, { s0, s1 })
		end
	end
	table.sort(flat, function(a, b) return a[1] < b[1] end)
	local merged = {}
	for _, iv in ipairs(flat) do
		local last = merged[#merged]
		if last and iv[1] <= last[2] then
			last[2] = max(last[2], iv[2])
		else
			table.insert(merged, { iv[1], iv[2] })
		end
	end
	local dash, pos = { "0" }, 0
	for _, iv in ipairs(merged) do
		table.insert(dash, n2(iv[1] - pos))
		table.insert(dash, n2(iv[2] - iv[1]))
		pos = iv[2]
	end
	table.insert(dash, n2(max(0, C - pos)))
	add(f('<circle class="%s" cx="%s" cy="%s" r="%s" fill="none" stroke="rgb(%s)" stroke-opacity="%s" stroke-width="%s" stroke-dasharray="%s"/>',
		cls, n2(g.cx), n2(g.cy), n2(r), rgb, op, n2(lw), table.concat(dash, " ")))
end

-- One ring: its pane's calls of the hour as ticks behind its head, in the order they began, the
-- newest at the head; a call that runs white, a done call its ring's color, a failed one red;
-- the next three ticks dark so the head shows; the rest of the ring a dim texture, from the ring's own seeded stream, so a ring with no new call draws the same pixels
-- again. label_out takes the place of the label's call when it is on this ring.
local function ring_svg(add, g, slot, p, key, label_out, heads, places)
	local r = g.maxR - (slot - 1) * g.gap
	local rgb = f("%d,%d,%d", p.rgb[1], p.rgb[2], p.rgb[3])
	local n = floor(r * 0.9 + 0.5)
	local step = 2 * pi / n
	local r8 = rng(pane_seed(p.pane))
	local h0 = floor(r8() * n)
	local ticks = {} -- oldest first: { state, call }; a call whose streak flies yet draws dark
	for _, c in ipairs(p.items) do
		local state = unlit(c) and "wait" or c.state
		for _ = 1, c.count do table.insert(ticks, { state = state, call = c }) end
	end
	local pulses = {} -- the lit ticks that run: each pulses
	local count = min(#ticks, n - 3)
	local total = #ticks + (S.aged[p.pane] or 0)
	local head = (h0 + total) % n
	-- no tick under a plate: 12 CSS px each side of it, in this drawing's units, as the plate is
	-- drawn at its CSS px size
	local gp = 12 / g.s / r
	-- the head tick's middle angle, for the drives (a head under a number's plate is not drawn)
	local ha = (-pi / 2 + head * step + step * 0.35) % (2 * pi)
	-- its middle, for the label, which never hides a ring's newest tick
	if heads then table.insert(heads, { x = g.cx + cos(ha) * r, y = g.cy + sin(ha) * r }) end
	add(f('<g class="rk-ring ring%02d" data-pane="%s" data-head="%.4f" data-r="%s">', slot,
		esc(p.pane), ha, n2(r)))
	add(f('<circle cx="%s" cy="%s" r="%s" fill="none" stroke="#ffffff" stroke-opacity="0.06" stroke-width="1"/>',
		n2(g.cx), n2(g.cy), n2(r - g.wid / 2 - 2)))
	-- ticks of one look share one dashed circle: the look is (kind, width step); four width steps
	local groups = {}
	local function put(kind, b, s0, s1)
		local key = kind .. b
		groups[key] = groups[key] or {}
		table.insert(groups[key], { s0, s1 })
	end
	local head_tick = nil
	for k = 0, n - 1 do
		local a0 = -pi / 2 + k * step
		local a1 = a0 + step * 0.7
		local v = r8()
		local wv = 0.45 + r8() * 0.55
		local b = min(3, floor((wv - 0.45) / 0.55 * 4))
		local lw = g.wid * (0.45 + (b + 0.5) * 0.55 / 4)
		local d = ((head - k) % n + n) % n
		local skip = d >= n - 3 or (a1 > pi - gp and a0 < pi + gp)
		if not skip and key then
			for _, a in ipairs({ a0, (a0 + a1) / 2, a1 }) do
				for _, rad in ipairs({ r - lw / 2, r, r + lw / 2 }) do
					local x, y = g.cx + cos(a) * rad, g.cy + sin(a) * rad
					if x >= key.x0 and x <= key.x1 and y >= key.y0 and y <= key.y1 then skip = true end
				end
			end
		end
		if d < count then
			-- the label's call: its tick's middle angle, drawn or under a plate
			local tick = ticks[#ticks - d]
			if label_out and tick.call == label_out.call then label_out.a, label_out.r = (a0 + a1) / 2, r end
			-- each call's tick place, for its traces (the newest tick of a call of many)
			if places and not places[tick.call.key] then
				places[tick.call.key] = { a = (a0 + a1) / 2, r = r }
			end
		end
		if not skip and d < count and ticks[#ticks - d].state == "wait" then
			-- its streak has not landed: the quiet texture
			local s0 = r * (a0 % (2 * pi))
			put(v > 0.75 and "dim35" or "dim12", b, s0, s0 + r * (a1 - a0))
		elseif not skip then
			local s0 = r * (a0 % (2 * pi))
			local s1 = s0 + r * (a1 - a0)
			if d < count then
				local state = ticks[#ticks - d].state
				if state == "run" then
					-- traces.pulse's tick: the ring's middle and radius, the tick's stretch along the
					-- ring (as dash_circle takes it) and its width
					table.insert(pulses, { cx = g.cx, cy = g.cy, r = r, s0 = s0, s1 = s1,
						lw = d == 0 and g.wid * wv or lw })
				end
				if d == 0 then
					head_tick = { s0 = s0, s1 = s1, lw = g.wid * wv, state = state }
				else
					put(state, b, s0, s1)
				end
			else
				-- the quiet texture: dim ticks, a few brighter
				put(v > 0.75 and "dim35" or "dim12", b, s0, s1)
			end
		end
	end
	local function lw_of(b) return g.wid * (0.45 + (b + 0.5) * 0.55 / 4) end
	for b = 0, 3 do
		dash_circle(add, g, r, groups["dim12" .. b] or {}, "tk dim", DIM, "0.132", lw_of(b))
		dash_circle(add, g, r, groups["dim35" .. b] or {}, "tk dim", DIM, "0.385", lw_of(b))
	end
	-- the glow (a blur of sigma b / 4): Tern's SVG has no filter element, so three wider faint
	-- strokes under each lit tick stand in
	local function glows(ivs, lw, blur, cls, color)
		local sigma = blur * g.sc / 4
		for _, t in ipairs({ 0.6, 1.2, 2.0 }) do
			local grow = t * sigma
			local wide = {}
			for _, iv in ipairs(ivs) do table.insert(wide, { iv[1] - grow, iv[2] + grow }) end
			dash_circle(add, g, r, wide, cls, color, "0.2", lw + 2 * grow)
		end
	end
	-- each state's look: its class words, color and stroke (red only on a failed call). A tick
	-- that runs is painted by its pulse alone (below): its stroke here is an unpainted mark that
	-- keeps its class for tests, with no glow, so the tick dims and brightens with its pulse.
	local LOOK = {
		done = { cls = "", rgb = rgb, op = "0.95", glow = true },
		run = { cls = " run", rgb = RUN_RGB, op = "0", glow = false },
		fail = { cls = " fail", rgb = FAIL_RGB, op = "0.95", glow = true },
	}
	for _, state in ipairs({ "done", "run", "fail" }) do
		local look = LOOK[state]
		for b = 0, 3 do
			local ivs = groups[state .. b]
			if ivs then
				if look.glow then glows(ivs, lw_of(b), 8, "halo" .. look.cls, look.rgb) end
				dash_circle(add, g, r, ivs, "tk call" .. look.cls, look.rgb, look.op, lw_of(b))
			end
		end
	end
	if head_tick then
		local look = LOOK[head_tick.state]
		local iv = { { head_tick.s0, head_tick.s1 } }
		if look.glow then glows(iv, head_tick.lw, 12, "halo" .. look.cls, look.rgb) end
		dash_circle(add, g, r, iv, "tk call head" .. look.cls, look.rgb, look.op, head_tick.lw)
	end
	-- the pulse on each tick that runs (traces.pulse, its keyframes in traces.css), in this
	-- drawing's units
	if traces then
		for _, tick in ipairs(pulses) do
			local ok, svg = pcall(traces.pulse, tick)
			if ok and type(svg) == "string" then add(svg) end
		end
	end
	add("</g>")
end

local function center_glow(add, g)
	-- the center glow: Tern's SVG has no radial gradient, so eight stacked discs
	local R = g.minR * 0.8
	add('<g class="rk-glow">')
	for i = 1, 8 do
		add(f('<circle cx="%s" cy="%s" r="%s" fill="rgb(255,106,61)" fill-opacity="0.025"/>', n2(g.cx), n2(g.cy),
			n2(R * i / 8)))
	end
	add("</g>")
end

-- The plates in CSS px: the number at max(8, min(11, gap * 0.5)) px, the gap the rings' spacing
-- in CSS px, weight 600; the box 16 px high, its 1 px edge inside it, and as wide as its two
-- digits drawn at that size plus PLATE_PAD on each side. Each plate sits on its ring where the
-- ring crosses the line to the left of the middle, but never closer to the plate outside it than
-- PLATE_GAP: where the rings are drawn close, the plates step inward in a row with that gap
-- between them. Each CSS px is 1 / g.s units.
-- Baseline to the middle of a capital or digit: half a fixed-width font's capital height, which
-- runs from about 0.64 to 0.73 em across the common fixed-width fonts; the middle of that range.
local CAP_MID = 0.35
local PLATE_PAD, PLATE_GAP = 3, 3
-- Each plate's middle x, in this drawing's units, by ring slot.
local function plate_xs(g, count)
	local s = g.s
	local fs_px = max(8, min(11, g.gap * s * 0.5))
	local bw = (2 * fs_px * CHAR_EM + 2 * PLATE_PAD) / s
	local xs, last = {}, nil
	for slot = 1, count do
		local x = g.cx - (g.maxR - (slot - 1) * g.gap)
		if last then x = max(x, last + bw + PLATE_GAP / s) end
		xs[slot], last = x, x
	end
	return xs, bw / 2, fs_px / s
end
local function plates_svg(add, g, rings, glides)
	local s = g.s
	local xs, bw, fs = plate_xs(g, #rings)
	local bh, px1 = 8 / s, 1 / s
	for slot, _ in ipairs(rings) do
		-- a plate whose ring glides at a close moves with it (traces.glide's plate group)
		if glides[slot] then add(f('<g class="%s">', glides[slot])) end
		local x = xs[slot]
		add(f('<rect x="%s" y="%s" width="%s" height="%s" fill="%s"/>', n2(x - bw), n2(g.cy - bh), n2(bw * 2),
			n2(bh * 2), PLATE))
		-- edged in its ring's color at 0.7, so a plate stepped off its ring still says whose it is
		local c = rings[slot].rgb
		add(f('<rect class="rk-plate" x="%s" y="%s" width="%s" height="%s" fill="none" stroke="rgb(%d,%d,%d)" stroke-opacity="0.7" stroke-width="%s"/>',
			n2(x - bw + px1 / 2), n2(g.cy - bh + px1 / 2), n2(bw * 2 - px1), n2(bh * 2 - px1), c[1], c[2], c[3],
			n2(px1)))
		-- on its baseline, the digits' middle on the box's: Tern draws dominant-baseline="middle"
		-- about 3 CSS px high, so the baseline is placed by hand
		add(f('<text x="%s" y="%s" fill="%s" font-family="%s" font-size="%s" font-weight="600" text-anchor="middle">%02d</text>',
			n2(x), n2(g.cy + CAP_MID * fs), PLATE_INK, MONO, n2(fs), slot))
		if glides[slot] then add("</g>") end
	end
end

-- The close glide: at a close each newer ring moves out one place, sliding there over about half
-- a second. Tern moves no circle's radius, but it scales a group, so a ring that moved is drawn
-- at its new radius r inside a group scaled about the rings' middle, from its old radius up to r,
-- by traces.glide's keyframe, `age` ms into the glide (a redraw carries it on); its plate goes
-- home with it. Nil when nothing glides for this ring (no glide, a ring that did not move, or a
-- pair of radii traces has no keyframe for: past twelve rings every ring shifts).
local function glide_of(g, p, r, age)
	local gl = S.glide
	local old = gl and gl.from[p.pane]
	if not old or not traces or type(traces.glide) ~= "function" then return nil end
	local go = geometry(g.phone, gl.count, g.s)
	local ok, ring_cls, plate_cls = pcall(traces.glide, go.maxR - (old - 1) * go.gap, r, age)
	if ok and type(ring_cls) == "string" and type(plate_cls) == "string" then
		return ring_cls, plate_cls
	end
	return nil
end

local LG_HEX = { "#ff6a3d", "#ffb25c", "#e6d2b8" } -- the rings' three colors, by number
local RING_CLS = { "lg1", "lg2", "lg3" } -- the same three in rings.css
local KEY_NOW_CHARS = 12 -- "right now": 12 characters, inside its 110 px column at 12 px

-- The key, its own drawing under the rings: the legend ("runs now", "done (the ring's own
-- color)", "failed"), then a head and each ring's number in its color, its name, "open for" in
-- the age words and "right now".
-- The phone's key drops "right now" and keeps its ridge key on the rings;
-- the desk's ridge key stands right of the rings' rows. `kw` is the drawing's width in CSS px
-- (key_widths, below), so its words draw at their own size. Its own drawing, so the minute wake
-- (schedule_age) draws the key again and nothing else.
-- The key's row height and its drawing's height in units, for its drawing and for the rings'
-- scale (drawing_scales): the legend's row, the key's line, the head, a row per ring or ridge.
-- The legend's three swatches, wrapping: each a 7 unit square, 11 units to its words, 18 to the
-- next; one that would pass the drawing's right edge less 12 units starts a new line, so
-- "failed" never runs past a folded phone's edge. Returns each swatch's { x, line } (line from 0)
-- and the line count. `kw` is the key drawing's viewBox width.
local LEGEND = {
	{ cls = "run", fill = "#ffffff", words = "runs now" },
	{ cls = "done", fill = "#ff6a3d", words = "done (the ring's own color)" },
	{ cls = "fail", fill = "#ff485c", words = "failed" },
}
local function legend_layout(kw, phone)
	local ch = (phone and 9.5 or 10) * CHAR_EM -- the legend's 10 units (9.5 on the phone)
	local at, sx, line = {}, 12, 0
	for i, sw in ipairs(LEGEND) do
		local w = 11 + (utf8.len(sw.words) or #sw.words) * ch
		if i > 1 and sx + w > kw - 12 then sx, line = 12, line + 1 end
		at[i] = { x = sx, line = line }
		sx = sx + w + 18
	end
	return at, line + 1
end

local function key_rows(model, phone, kw)
	local lh = phone and 15 or 17 -- 10 px words at line-height 1.7
	local ridged = (not phone) and #model.ridges > 0
	local rows = max(#model.rings, ridged and #model.ridges or 0)
	local _, lines = legend_layout(max(220, floor(kw)), phone)
	local top = 8 + lh * lines + 8 -- the legend's lines, then the key's line
	return lh, floor(top + 6 + lh * (1 + rows) + 8 + 0.5), ridged, top
end

-- The key's rows in CSS px: the number, the name, "open for" and "right now" at 12 CSS px, the
-- number in its ring's color at weight 600; the head at 11. The columns: 12 px in, the number's
-- 26, the name, "open for" 76 wide, "right now" 110, 8 px between. `kw` is the drawing's width in
-- CSS px; a unit is kw over the viewBox's width (the viewBox is 220 at least). The legend and the
-- ridge column are in units.
local KEY_PX, KEY_HEAD_PX = 12, 11
local function key_drawing(model, kw, phone)
	local fs = phone and 9.5 or 10 -- the legend and the ridge column
	local ch = fs * CHAR_EM
	local kpx = kw
	kw = max(220, floor(kw))
	local u = kw / max(1, kpx) -- units per CSS px
	local kfs, kch = KEY_PX * u, KEY_PX * CHAR_EM * u
	local lh, h, ridged, top = key_rows(model, phone, kw)
	local rw = ridged and min(300, floor(kw * 0.36)) or 0
	local w = kw - (ridged and (rw + 16) or 0) -- the rings' columns
	-- the phone has no "right now" column (`phone and nil or x` is always x in Lua, so an if)
	local no_x, nm_x = 12 * u, (12 + 26 + 8) * u
	local now_x = nil
	if not phone then now_x = w - (12 + 110) * u end
	local age_r = phone and (w - 12 * u) or (now_x - 8 * u)
	local name_chars = max(4, floor((age_r - (76 + 8) * u - nm_x) / kch))
	local out = {}
	local function add(s) table.insert(out, s) end
	add(f('<svg xmlns="http://www.w3.org/2000/svg" class="rk-keysvg %s" viewBox="0 0 %d %d" width="%d" height="%d" data-name-chars="%d" data-ridge-w="%d">',
		phone and "rk-key-phone" or "rk-key-desk", kw, h, kw, h, name_chars, rw))
	local ty = 8 + lh / 2
	local function text(tx, cls, fill, s, anchor, size, weight)
		add(f('<text class="%s" x="%s" y="%s" fill="%s" font-family="%s" font-size="%s"%s dominant-baseline="middle"%s>%s</text>',
			cls, n2(tx), n2(ty), fill, MONO, size and n2(size) or tostring(fs),
			weight and (' font-weight="' .. weight .. '"') or "", anchor and (' text-anchor="' .. anchor .. '"') or "",
			esc(s)))
	end
	-- the legend's three squares, wrapping (legend_layout)
	local legend_y = ty
	for i, at in ipairs((legend_layout(kw, phone))) do
		local sw = LEGEND[i]
		ty = legend_y + at.line * lh
		add(f('<rect class="rk-lgd %s" x="%s" y="%s" width="7" height="7" fill="%s"/>', sw.cls, n2(at.x),
			n2(ty - 3.5), sw.fill))
		text(at.x + 11, "rk-lgw", "#9d9893", sw.words)
	end
	-- the key's line
	add(f('<path class="rk-kline" d="M0 %sH%d" stroke="#ffffff" stroke-opacity="0.075" stroke-width="1"/>',
		n2(top - 0.5), kw))
	ty = top + 6 + lh / 2
	-- the key's head: no, session, open for, right now
	local hfs = KEY_HEAD_PX * u
	text(no_x, "rk-lh", "#aaa49f", "NO", nil, hfs)
	text(nm_x, "rk-lh", "#aaa49f", "SESSION", nil, hfs)
	text(age_r, "rk-lh", "#aaa49f", "OPEN FOR", "end", hfs)
	if now_x then text(now_x, "rk-lh", "#aaa49f", "RIGHT NOW", nil, hfs) end
	if ridged then text(kw - rw + 10, "rk-lh", "#aaa49f", "RIDGES · TOKENS / PROJECT · 1 H") end
	local head_ty = ty
	for i, p in ipairs(model.rings) do
		ty = head_ty + i * lh
		local hex = LG_HEX[p.hue] -- its session's color, never its number's
		text(no_x, "rk-no", hex, f("%02d", i), nil, kfs, "600")
		text(nm_x, "rk-nm", "#b8b1aa", clip(string.upper(p.name), name_chars), nil, kfs)
		text(age_r, "rk-ag", "#9d9893", p.age, "end", kfs)
		if now_x and p.now then
			text(now_x, "rk-now on", "#ffffff",
				clip((p.now.tool or KIND_WORD[p.now.kind] or p.now.kind) .. " runs", KEY_NOW_CHARS), nil, kfs)
		elseif now_x then
			text(now_x, "rk-now", "#9d9893", "quiet", nil, kfs)
		end
	end
	if ridged then
		local x = kw - rw
		for i, rd in ipairs(model.ridges) do
			ty = head_ty + i * lh
			local right = tokens_word(rd.tokens)
			local chars = floor((rw - 10 - 30 - (#right + 2) * ch) / ch)
			text(x + 10, "rk-tri", "rgb(" .. rd.rgb .. ")", "▲")
			text(x + 30, "rk-rn" .. (rd.gray and " rk-kg" or ""), "#a39d98", clip(string.upper(rd.name), chars))
			text(x + rw - 10, "rk-ct", "#9d9893", right, "end")
		end
	end
	add("</svg>")
	return table.concat(out)
end

-- The label: on the newest call that runs across all rings, a box 30 px out from its tick along
-- the tick's own direction, on that side, with a leader; line 1 the tool in capitals, a middle
-- dot and the ring's number, line 2 the call's words. None while no call runs.
local function label_svg(add, model, g, at)
	local lab = model.label
	if not lab or not at.a then return end
	local c, p = lab.call, lab.ring
	-- in CSS px: both lines 10 px, 8 px in, at 11 and 24 px down a box 34 high, its 1 px edge
	-- inside it; a CSS px is 1 / g.s units. Both lines are cut so the box fits the drawing's width
	-- (at most 40 characters).
	local s = g.s
	local px1 = 1 / s
	local cw = 10 * CHAR_EM / s
	local room = max(8, floor((g.W - 8 - 16 / s) / cw))
	local l1 = clip(string.upper(c.tool or KIND_WORD[c.kind] or c.kind), min(40, room) - 5) .. f(" · %02d", p.no)
	local l2 = clip(c.arg or p.name, max(utf8.len(l1) or #l1, min(40, room)))
	local w = max(utf8.len(l1) or #l1, utf8.len(l2) or #l2) * cw + 16 / s
	local h = 34 / s
	local tx, ty = g.cx + cos(at.a) * at.r, g.cy + sin(at.a) * at.r
	local right = cos(at.a) >= 0
	-- inside the drawing
	local left = 4
	local function inside(x, y)
		return max(left, min(g.W - w - 4, x)), max(4, min(g.H - h - 4, y))
	end
	-- 30 px out along the tick's direction; where the drawing's edge pushes that box back over the
	-- tick, 30 px above it, below it, then inward: the label never hides the tick it names. Nor any
	-- ring's newest tick: the same four places with a longer leader, 30, 60, 90 and 120 CSS px,
	-- until one clears every head. If none clears them, the first place clear of its own tick.
	local function places(d)
		local ox, oy = tx + cos(at.a) * d, ty + sin(at.a) * d
		return {
			{ right and ox or (ox - w), oy - h / 2 },
			{ tx - w / 2, ty - d - h },
			{ tx - w / 2, ty + d },
			{ right and (tx - d - w) or (tx + d), ty - h / 2 },
		}
	end
	local clear = 6 + g.wid
	local hm = g.wid / 2 + 3 -- a head tick's half width, and a little
	local function hides(x, y, px, py, m)
		return px > x - m and px < x + w + m and py > y - m and py < y + h + m
	end
	local function hides_a_head(x, y)
		for _, hd in ipairs(at.heads or {}) do
			if hides(x, y, hd.x, hd.y, hm) then return true end
		end
		return false
	end
	local x, y, fx, fy
	for _, d in ipairs({ 30, 30 / s, 60 / s, 90 / s, 120 / s }) do
		for _, t in ipairs(places(d)) do
			local cx_, cy_ = inside(t[1], t[2])
			if not hides(cx_, cy_, tx, ty, clear) then
				if not fx then fx, fy = cx_, cy_ end
				if not hides_a_head(cx_, cy_) then x, y = cx_, cy_ break end
			end
		end
		if x then break end
	end
	if not x then
		x, y = fx, fy
		if not x then x, y = inside(places(30)[1][1], places(30)[1][2]) end
	end
	local lx, ly = max(x, min(x + w, tx)), max(y, min(y + h, ty)) -- the leader meets the box
	add('<g class="rk-label">')
	add(f('<path d="M%s %sL%s %s" stroke="#ffffff" stroke-opacity="0.7" stroke-width="%s"/>', n2(tx), n2(ty), n2(lx),
		n2(ly), n2(px1)))
	add(f('<rect x="%s" y="%s" width="%s" height="%s" fill="#141416" stroke="#ffffff" stroke-opacity="0.7" stroke-width="%s"/>',
		n2(x + px1 / 2), n2(y + px1 / 2), n2(w - px1), n2(h - px1), n2(px1)))
	-- each line on its baseline, its capitals' middle at 11 and 24 px (Tern draws
	-- dominant-baseline="middle" about 3 CSS px high, so the baseline is placed by hand)
	add(f('<text x="%s" y="%s" fill="#ffffff" font-family="%s" font-size="%s" font-weight="600">%s</text>',
		n2(x + 8 / s), n2(y + (11 + CAP_MID * 10) / s), MONO, n2(10 / s), esc(l1)))
	add(f('<text x="%s" y="%s" fill="#b8b1aa" font-family="%s" font-size="%s">%s</text>',
		n2(x + 8 / s), n2(y + (24 + CAP_MID * 10) / s), MONO, n2(10 / s), esc(l2)))
	add("</g>")
end

-- The phone's ridge key, on the rings, 12 units in from the left and the foot; each ridge's name
-- cut to RIDGE_KEY_CHARS
local RIDGE_KEY_CHARS = 28
local function key_box(model, g)
	if #model.ridges == 0 then return nil end
	local lh = 15.7 -- 9.5px at line-height 1.65
	local h = (1 + #model.ridges) * lh + 6
	local w = 170
	for _, rd in ipairs(model.ridges) do
		local name = clip(rd.name, RIDGE_KEY_CHARS)
		w = max(w, ((utf8.len(name) or #name) + #tokens_word(rd.tokens) + 5) * 9.5 * CHAR_EM + 14)
	end
	local x, y = 12, g.H - 12 - h
	return { x = x, y = y, w = w, h = h, lh = lh, x0 = x - 3, y0 = y - 3, x1 = x + w + 3, y1 = y + h + 3 }
end

local function key_svg(add, model, kb)
	if not kb then return end
	add('<g class="rk-key">')
	add(f('<rect class="rk-key-box" x="%s" y="%s" width="%s" height="%s" fill="rgb(44,42,48)" fill-opacity="0.92" stroke="#ffffff" stroke-opacity="0.12" stroke-width="1"/>',
		n2(kb.x + 0.5), n2(kb.y + 0.5), n2(kb.w - 1), n2(kb.h - 1)))
	local ty = kb.y + 3 + kb.lh / 2
	local function text(tx, fill, s, anchor)
		add(f('<text x="%s" y="%s" fill="%s" font-family="%s" font-size="9.5" dominant-baseline="middle"%s>%s</text>',
			n2(tx), n2(ty), fill, MONO, anchor and (' text-anchor="' .. anchor .. '"') or "", esc(s)))
	end
	text(kb.x + 7, "#8f8a87", "RIDGES · TOKENS · 1 H")
	ty = ty + kb.lh
	for _, rd in ipairs(model.ridges) do
		text(kb.x + 7, "rgb(" .. rd.rgb .. ")", "▲")
		text(kb.x + 20, "#a39d98", clip(rd.name, RIDGE_KEY_CHARS))
		text(kb.x + kb.w - 7, "#8f8a87", tokens_word(rd.tokens), "end")
		ty = ty + kb.lh
	end
	add("</g>")
end

-- `places` (optional) takes each call's tick place { a, r } in this drawing's units, by call key.
local function rings_svg(model, phone, scale, places)
	local g = geometry(phone, #model.rings, scale)
	local out = {}
	local function add(s) table.insert(out, s) end
	-- data-scale: the CSS px a unit is drawn at, as drawing_scales reckons it (for the drives)
	add(f('<svg xmlns="http://www.w3.org/2000/svg" class="rk-svg %s" viewBox="0 0 %d %d" width="%d" height="%d" data-scale="%.4f">',
		phone and "rk-phone" or "rk-desk", g.W, g.H, g.W, g.H, g.s))
	ridges_svg(add, g, model.ridges)
	streaks_svg(add, g, model.rings)
	local key = phone and key_box(model, g) or nil
	local at = { call = model.label and model.label.call, heads = {} }
	local age = S.glide and tern.now() - S.glide.at
	local plate_glides = {}
	for slot, p in ipairs(model.rings) do
		local r = g.maxR - (slot - 1) * g.gap
		local ring_cls, plate_cls = nil, nil
		if age then ring_cls, plate_cls = glide_of(g, p, r, age) end
		if ring_cls then
			add(f('<g transform="translate(%s %s)"><g class="%s"><g transform="translate(%s %s)">', n2(g.cx),
				n2(g.cy), ring_cls, n2(-g.cx), n2(-g.cy)))
		end
		ring_svg(add, g, slot, p, key, (model.label and model.label.ring == p) and at or nil, at.heads,
			places)
		if ring_cls then add("</g></g></g>") end
		plate_glides[slot] = plate_cls
	end
	center_glow(add, g)
	plates_svg(add, g, model.rings, plate_glides)
	if phone then key_svg(add, model, key) end
	label_svg(add, model, g, at)
	add("</svg>")
	return table.concat(out), g
end

-- ---------------------------------------------------------------- the small SVGs

-- Calls per minute over the 40 minutes up to the newest call, oldest at the left: anchored on
-- the calls, not the clock, so nothing moves while nothing happens
-- and a restart draws the same bars.
local function hist_svg(model)
	local bins = {}
	for i = 1, 40 do bins[i] = 0 end
	for _, r in ipairs(model.stream) do
		local m = floor((model.anchor - r.end_t) / 60)
		if m >= 0 and m < 40 then bins[40 - m] = bins[40 - m] + r.count end
	end
	local top = 1
	for i = 1, 40 do top = max(top, bins[i]) end
	local out = { '<svg xmlns="http://www.w3.org/2000/svg" class="rk-hist" viewBox="0 0 400 100" preserveAspectRatio="none" width="400" height="100">' }
	for i = 1, 40 do
		local h = bins[i] > 0 and max(4, 96 * bins[i] / top) or 2
		local x = (i - 1) * 10
		if i > 34 then
			-- the newest bars orange on their top 30 %
			table.insert(out, f('<rect x="%d" y="%s" width="8" height="%s" fill="#3a3634"/>', x, n2(100 - h), n2(h)))
			table.insert(out, f('<rect x="%d" y="%s" width="8" height="%s" fill="#ff6a3d"/>', x, n2(100 - h), n2(h * 0.3)))
		else
			table.insert(out, f('<rect x="%d" y="%s" width="8" height="%s" fill="#3a3634"/>', x, n2(100 - h), n2(h)))
		end
	end
	table.insert(out, "</svg>")
	return table.concat(out), top
end

-- Each ring's calls over the hour up to the newest call, in 24 steps of two and a half minutes
-- ("Pane × time"), anchored as the bars are.
local function heat_svg(model)
	local out = { '<svg xmlns="http://www.w3.org/2000/svg" class="rk-heat" viewBox="0 0 240 120" preserveAspectRatio="none" width="240" height="120">' }
	local cells, top = {}, 1
	for i, p in ipairs(model.rings) do
		cells[i] = {}
		for j = 1, 24 do cells[i][j] = 0 end
		for _, t in ipairs(p.times) do
			local b = floor((model.anchor - t) / 150)
			if b >= 0 and b < 24 then
				cells[i][24 - b] = cells[i][24 - b] + 1
				top = max(top, cells[i][24 - b])
			end
		end
	end
	for i = 1, SLOTS do
		for j = 1, 24 do
			local v = cells[i] and cells[i][j] / top or 0
			local fill
			if v > 0.93 then
				fill = 'fill="#fff1e8"'
			elseif v > 0 then
				-- warmer and brighter as the cell's count grows
				fill = f('fill="rgb(255,%d,%d)" fill-opacity="%.2f"', floor(110 + v * 70 + 0.5), floor(60 + v * 30 + 0.5),
					max(0.08, v * v * 0.7))
			else
				fill = 'fill="#ffffff" fill-opacity="0.04"'
			end
			table.insert(out, f('<rect x="%s" y="%s" width="8" height="8" %s/>', n2((j - 1) * 10 + 1), n2((i - 1) * 10 + 1), fill))
		end
	end
	table.insert(out, "</svg>")
	return table.concat(out)
end

-- ---------------------------------------------------------------- the view

local el = function(tag, props, kids) return tern.ui.el(tag, props, kids) end

local function blob(cx, slot, text, alt)
	local cache = S.blobs[cx.pane] or {}
	S.blobs[cx.pane] = cache
	local c = cache[slot]
	local changed = not c or c.text ~= text
	if changed then
		c = { text = text, id = cx:blob(text, "image/svg+xml") }
		cache[slot] = c
	end
	-- a drive's switch: with <data>/rings-debug there, each drawing is kept beside it, when it
	-- changes or when its file is gone (a test that removes it sees the next draw, changed or not)
	if S.ctx and S.ctx.data and tern.fs.exists(S.ctx.data .. "/rings-debug") then
		if changed or not tern.fs.exists(S.ctx.data .. "/drawn-" .. slot .. ".svg") then
			pcall(tern.fs.write, S.ctx.data .. "/drawn-" .. slot .. ".svg", text)
		end
	end
	return tern.ui.node("image", { blob = c.id, alt = alt })
end

local function head_row(title, sub, right, phone_sub)
	local kids = { el("b", { text = title }) }
	if sub then table.insert(kids, el("span", { class = "rk-sub", text = sub })) end
	-- the phone's own words beside the title, shown under rk-narrow only
	if phone_sub then table.insert(kids, el("span", { class = "rk-sub rk-sub-phone", text = phone_sub })) end
	if right then table.insert(kids, el("span", { class = "rk-r", text = right })) end
	return el("div", { class = "rk-ph" }, kids)
end

local function row_name(model, r)
	local t, n = model.tabbed[r.pane], model.named[r.pane]
	return pair_name(r.pane, r.tab or (t and t.tab), r.title or (n and n.title))
end

-- The desk's list scrolls: its newest STREAM_KEEP finished calls of the hour, each row keyed. The
-- phone's lists keep the rows their boxes hold (rows_fit).
-- The list's row: the time, the ring's number in its ring's color (`··` once its pane closed),
-- the tool, the call's words as plain text (rings.css cuts them with an ellipsis to fit), then
-- `ok 1.2 s` or `failed 0.8 s` (a line with no secs says `ok`); a failed row's tool and result
-- red (rings.css .bad).
local STREAM_KEEP = 200
local function stream_rows(model, rows, keyed)
	local out = {}
	local now_ms = tern.now()
	-- the rows that have landed: a row whose ribbon still flies is not in the list yet
	local shown = {}
	for _, c in ipairs(model.stream) do
		if #shown >= rows then break end
		if not S.hold[c.key] then table.insert(shown, c) end
	end
	for _, c in ipairs(shown) do
		local r = c.endr
		local no, hue = model.number[c.pane], model.hue[c.pane]
		local failed = c.state == "fail"
		-- lit for 900 ms from its ribbon's landing
		local at = S.landed[c.key]
		local lit = at ~= nil and now_ms - at < LIT_MS
		local cls = "rk-row" .. (lit and " new" or "") .. (failed and " bad" or "")
		local said = (failed and "failed" or "ok") .. (c.secs and f(" %.1f s", c.secs) or "")
		-- a scrolling list's row keeps its own id (its end line's number in the calls file), so
		-- Tern moves it as rows land above it and the list keeps its scroll place
		local key = keyed and ("c" .. tostring(c.endr.n)) or nil
		table.insert(out, el("div", { class = cls, key = key }, {
			el("span", { class = "tm", text = os.date("%H:%M:%S", floor(c.end_t)) }),
			-- the number in its session's color, never its number's
			el("span", { class = (no and hue) and ("rn " .. RING_CLS[hue]) or "rn",
				text = no and f("%02d", no) or "··" }),
			el("b", { text = c.tool or KIND_WORD[c.kind] or c.kind }),
			-- a line with no tab takes its pane's newest tab, a line with no title its pane's newest
			-- named line's title, as its ring does
			el("span", { class = "arg", text = c.arg or row_name(model, r) }),
			el("span", { class = "rs", text = said }),
		}))
	end
	if #out == 0 then
		table.insert(out, el("div", { class = "rk-row rk-quiet", text = "no calls in the last hour" }))
	end
	return out
end

-- The tools box: a row per kind (Claude, Codex, Run), counted from finished calls (end lines),
-- and only the rows the box holds (`fit`, rows_fit), so no row is cut by the box's edge.
local function tools_rows(model, fit)
	local by, order = {}, {}
	for _, r in ipairs(model.stream) do
		local k = KIND_WORD[r.kind] or r.kind
		if not by[k] then by[k] = 0 table.insert(order, k) end
		by[k] = by[k] + r.count
	end
	table.sort(order, function(a, b)
		if by[a] ~= by[b] then return by[a] > by[b] end
		return a < b
	end)
	local top = order[1] and by[order[1]] or 1
	local out = {}
	for i = 1, min(fit, #order) do
		local k = order[i]
		local w = floor(20 * by[k] / top + 0.5) * 5
		table.insert(out, el("div", { class = "rk-hb" }, {
			el("span", { class = "nm", text = k }),
			el("span", { class = "bar" }, { el("i", { class = "w" .. w }) }),
			el("span", { class = "ct", text = tostring(by[k]) }),
		}))
	end
	return out, #order
end


-- The vitals box (660 by 318 on the desk), filled by vitals.draw(box): an SVG fragment for
-- box = { x, y, w, h } in this drawing's own units (or a ui node).
-- On the open phone (width_class's rk-narrow without rk-fold) the box is the phone's own 214 px
-- column (rings.css) and vitals.draw stacks its column in it at 1:1; its height is the block's,
-- less the root's 10 px foot, the "Vitals" head (30 px and its line) and the pane's two border
-- lines.
-- The SVG keeps its top edge (xMidYMin), so a height a little off scales it, never cuts it.
local VIT_W, VIT_H = 660, 318
local VIT_PHONE_W = 212 -- the 214 px column less the pane's two border lines
local VIT_PHONE_CHROME = 10 + 31 + 2
-- The folded phone draws the column too: at the folded body's own width (the block less the
-- root's two 10 px sides and the pane's two border lines), and its own least height, since folded
-- the vitals is the scroll's third row, under the rest. rings.css sizes it by its width with the
-- height from the viewBox, so the row is its own height.
-- On the desk the box is the right column (rings.css: clamp(360px, 34.4%, 660px) of the root's
-- inner width) by 318 px, less the pane's border lines. Where that column would draw the 660 px
-- panel below VIT_MIN_SCALE, its words would be too small to read, so the box draws the column
-- at 1:1 in the column's own width instead.
local VIT_FOLD_CHROME_W = 10 + 10 + 2
local VIT_FOLD_H = 380
local VIT_MIN_SCALE = 0.85
-- Every picked row shows whole. A column stacks its sections, so with many rows it can reach past
-- its box: then the desk's box draws the panel's own grid instead (two sections side by side,
-- Context beside Usage and the graphics card beside Disk, as the look's own panel draws them),
-- scaled to fit; the phone, too narrow for two, draws the column as tall as its rows and its box
-- scrolls (rings.css, .rk-vit-tall). With fewer rows the column fits and draws as before.
local VIT_FOOT = 6 -- room under the lowest word of a tall column

-- The lowest edge the drawing reaches, in its own units: a rect's foot, a circle's, and a word's
-- (its baseline and a quarter of its size for the letters' tails).
local function drawn_foot(svg)
	local low = 0
	for tag, a in string.gmatch(svg, "<(%a+)([^>]*)>") do
		local y = tonumber(string.match(a, ' y="([%d%.%-]+)"'))
		if tag == "rect" and y then
			low = max(low, y + (tonumber(string.match(a, ' height="([%d%.]+)"')) or 0))
		elseif tag == "text" and y then
			low = max(low, y + 0.25 * (tonumber(string.match(a, ' font%-size="([%d%.]+)"')) or 0))
		elseif tag == "circle" then
			local cy = tonumber(string.match(a, ' cy="([%d%.%-]+)"'))
			if cy then low = max(low, cy + (tonumber(string.match(a, ' r="([%d%.]+)"')) or 0)) end
		end
	end
	return low
end

local function vitals_box(cx)
	local body = nil
	local v = S.ctx and S.ctx.vitals
	local bw, bh = block_px(cx)
	local phone = is_phone(cx)
	local column = phone
	local w, h = VIT_W, VIT_H
	if phone and is_fold(cx) then
		w, h = max(VIT_PHONE_W, floor(bw - VIT_FOLD_CHROME_W)), VIT_FOLD_H
	elseif phone then
		w, h = VIT_PHONE_W, max(380, floor(bh - VIT_PHONE_CHROME))
	else
		local inner = bw - 20
		local right = min(660, max(360, inner * 0.344)) - 2
		if right / VIT_W < VIT_MIN_SCALE then
			-- one cell narrower than reckoned: the block's cells can overstate its width by up to a
			-- cell, and the column must never be drawn below 1:1
			w, h, column = floor(right - (cell())), VIT_H - 2, true
		end
	end
	local layout = phone and "phone" or (column and "desk column" or "desk")
	local tall = nil -- the tall column's own height, when its box scrolls
	local vw, vh, fit = w, h, column and ' preserveAspectRatio="xMidYMin meet"' or ""
	if v and type(v.draw) == "function" then
		local function draw(as_column, dw, dh)
			return pcall(v.draw, { x = 0, y = 0, w = dw, h = dh, phone = phone, column = as_column,
				char_em = CHAR_EM, numbers = S.model and S.model.number })
		end
		local ok, got = draw(column, w, h)
		if ok and type(got) == "string" and column then
			local foot = drawn_foot(got)
			if foot > h + 0.5 and not phone then
				-- the grid at the panel's own size, scaled into the box and centred in it
				local ok2, grid = draw(false, VIT_W, VIT_H)
				if ok2 and type(grid) == "string" then
					got, layout = grid, "desk grid, the column would reach past the box"
					vw, vh, fit = VIT_W, VIT_H, ' preserveAspectRatio="xMidYMid meet"'
				end
			elseif foot > h + 0.5 then
				tall = math.ceil(foot + VIT_FOOT)
				vh = tall
				layout = layout .. f(", %d tall, the box scrolls", tall)
			end
		end
		if not ok then
			log("vitals.draw failed: " .. tostring(got))
		elseif type(got) == "string" then
			body = blob(cx, "vitals", f('<svg xmlns="http://www.w3.org/2000/svg" class="rk-vitals" viewBox="0 0 %d %d" width="%d" height="%d"%s>',
				vw, vh, w, tall or h, fit) .. got .. "</svg>", "vitals")
		elseif got ~= nil then
			body = got
		end
	end
	local said = f("vitals box: %s, %d x %d", layout, w, h)
	if said ~= S.vit_said then S.vit_said = said log(said) end
	return el("section", { class = "rk-pane rk-vit" }, {
		el("div", { class = "rk-ph rk-ph-phone" }, { el("b", { text = "Vitals" }) }),
		el("div", { class = "rk-pb rk-vit-body" .. (tall and " rk-vit-tall" or "") }, body and { body } or {}),
	})
end

-- The layout's width from the block's own width in CSS px (its cells times the cell): the desk
-- from DESK_MIN_PX, the open phone below, the folded phone below FOLD_BELOW_PX. Tern's sheets
-- take no container query.
local function width_class(cx)
	if is_fold(cx) then return "rk-narrow rk-fold" end
	if is_phone(cx) then return "rk-narrow" end
	return "rk-wide"
end

-- How many rows the list's panel holds, from the block's own size in cells, since Tern's sheets
-- take no container query. The desk: the small boxes take what the grid leaves under the vitals
-- (rings.css: the root's 10 px foot, the 58 px header and its 10 px gap, the vitals' 318 px and
-- the 10 px gap, the pane's two border lines), the stream 1.35 of their 3.3 fr less the two 1 px
-- gaps; inside it the 8 + 8 px padding, its head (16 px) and the list's 6 px margin; a row
-- 10.5 px at line-height 1.66. The phone, open and folded: the small boxes are 262 px
-- (.rk-narrow), the stream (6 + 8 px padding, its head), a row 9.5 px at 1.58. The tools box
-- (desk only): 1 of the small boxes' 3.3 fr, its 8 + 8 px padding, its head (16 px) and the bars'
-- 6 px margin, a bar row 13 px and its 5 px gap.
local DESK_ROW_H, PHONE_ROW_H = 10.5 * 1.66, 9.5 * 1.58
local TOOL_ROW_H = 13 + 5
local function rows_fit(cx)
	local _, h = block_px(cx)
	local mini = h - 10 - 58 - 10 - 318 - 10 - 2
	local stream = (mini - 2) * 1.35 / 3.3
	local desk = max(1, floor((stream - 8 - 8 - 16 - 6) / DESK_ROW_H))
	local tail = 262 - 2 - 6 - 8 - 16
	local tools = floor(((mini - 2) * 1 / 3.3 - 8 - 8 - 16 - 6 + 5) / TOOL_ROW_H)
	return desk, max(1, floor(tail / PHONE_ROW_H)), max(1, tools)
end

-- The key drawings' widths in CSS px, from the block's width in cells (rings.css): the desk's
-- rings column is the grid less its 10 px gap and the right column (clamp(360px, 34.4%, 660px)),
-- inside the root's two 10 px sides; the open phone's is the grid less its 8 px gap and the 214 px
-- vitals; the folded phone's the whole grid; each less the pane's two border lines.
local function key_widths(cx)
	local inner = block_px(cx) - 20
	local desk = inner - 10 - min(660, max(360, inner * 0.344)) - 2
	local phone = is_fold(cx) and (inner - 2) or (inner - 8 - 214 - 2)
	return desk, phone
end

-- The CSS px a unit of each rings drawing is drawn at, from the block's size in cells as rows_fit
-- and key_widths read it, since Tern tells a block nothing finer: the drawing's box is
-- its pane's inner width by what its pane leaves under the head and over the key (rings.css), and
-- its viewBox meets that box, so the scale is the smaller ratio. The desk: the block less the
-- root's 10 px foot, the 58 px header and its 10 px gap, the pane's two border lines and its head
-- (30 px and its line), less the key's drawn height. The open phone: the block less the foot, the
-- grid's 8 px gap and the 262 px small boxes, then the same. The folded phone: its art is 300 px
-- high (rings.css .rk-fold .rk-art). At the measured cell, 159 x 45 cells draw the desk drawing
-- within 0.1 px of this reckoning.
local DESK_CHROME_H = 10 + 58 + 10
local PHONE_CHROME_H = 10 + 8 + 262
local PANE_CHROME_H = 2 + 31
local FOLD_ART_H = 300
-- the key drawing's height in CSS px: it is drawn as wide as its pane
local function key_h(model, phone, kw)
	local _, h = key_rows(model, phone, kw)
	return h * kw / max(220, floor(kw))
end
-- The key box's height class: the box is held at least at the key drawing's height as key_rows
-- reckons it, so a moment where Tern shows no key image (its alt and placeholder, at a close)
-- keeps the box, and the rings art over it, where art_boxes puts them.
-- rings.css holds one class per height a key takes, rk-kh-<h>: the desk's 64 + 17 x rows and the
-- phone's 45 + 15 x (legend lines + rows), up to 30 rows. key_h is h x kw / floor(kw), under 1 px
-- above h while h is less than kw. A key narrower than 220 units (scaled) or a height with no
-- class gets no pin, so its box takes its image's height.
local function key_pin(model, phone, kw)
	if floor(kw) < 220 then return "" end
	local _, h = key_rows(model, phone, kw)
	return " rk-kh-" .. h
end
-- Each rings drawing's box in CSS px from the root's top left, { x, y, w, h }: the pane's inner
-- width by what its pane leaves under its head (one border line and the 31 px head) and over the
-- key. The desk's pane starts under the header (58 px and its 10 px gap); the phones' at the top.
local function art_boxes(cx, model)
	local _, block_h = block_px(cx)
	local desk_kw, phone_kw = key_widths(cx)
	local desk = { x = 10 + 1, y = 58 + 10 + 1 + 31, w = desk_kw,
		h = block_h - DESK_CHROME_H - PANE_CHROME_H - key_h(model, false, desk_kw) }
	local phone = { x = 10 + 1, y = 1 + 31, w = phone_kw, h = FOLD_ART_H }
	if not is_fold(cx) then phone.h = block_h - PHONE_CHROME_H - PANE_CHROME_H - key_h(model, true, phone_kw) end
	return desk, phone
end
local function drawing_scales(cx, model)
	local da, pa = art_boxes(cx, model)
	local d, p = geometry(false, 0), geometry(true, 0)
	local desk = min(da.w / d.W, da.h / d.H)
	local phone = min(pa.w / p.W, pa.h / p.H)
	return max(0.05, desk), max(0.05, phone)
end

-- ---------------------------------------------------------------- the traces' layer

-- The fly layer: one drawing over the whole tab in CSS px from the root's top left, laid out as
-- rings.css lays the tab (the same reckoning from the block's cells as rows_fit, key_widths and
-- drawing_scales: Tern tells a block nothing finer). It gives the shown rings drawing's place
-- (origin and scale; its viewBox meets its box, centred) and the list's top line, where a ribbon
-- lands: 16 px into the list and the middle of its top row.
local function fly_layout(cx, model, desk_s, phone_s)
	local W, H = block_px(cx)
	local inner = W - 20 -- the root's two 10 px sides
	local da, pa = art_boxes(cx, model)
	local L = { W = W, H = H, phone = is_phone(cx) }
	local art, s = da, desk_s
	if L.phone then art, s = pa, phone_s end
	-- the stream box: its pane's 1 px edge, then its 18 px left padding, then 16 px in
	if not L.phone then
		-- the small boxes' pane is the right column's second row, under the vitals' 318 px and the
		-- 10 px gap; the stream its first box, 8 px padding, its 16 px head, the list's 6 px margin
		local right = min(660, max(360, inner * 0.344))
		L.list_x = 10 + (inner - 10 - right) + 10 + 1 + 18 + 16
		L.list_y = 58 + 10 + 318 + 10 + 1 + 8 + 16 + 6 + DESK_ROW_H / 2
	else
		-- the open phone: the small boxes are the grid's last 262 px, over the root's 10 px foot;
		-- folded, they follow the rings' pane (its edges, head, 300 px art and key) and the 8 px
		-- gap. Their stream: 6 px padding on top, its 16 px head, no margin.
		local mini_y = H - 10 - 262
		if is_fold(cx) then mini_y = 2 + 31 + FOLD_ART_H + key_h(model, true, pa.w) + 8 end
		L.list_x = 10 + 1 + 18 + 16
		L.list_y = mini_y + 1 + 6 + 16 + PHONE_ROW_H / 2
	end
	local g = geometry(L.phone, #model.rings, s)
	L.g, L.s = g, s
	L.ox, L.oy = art.x + (art.w - g.W * s) / 2, art.y + (art.h - g.H * s) / 2
	return L
end

local function xy(x, y) return { x, y, x = x, y = y } end

-- How long a trace of each kind flies, from traces.alive (its first ms not alive), found once.
local LIFE = {}
local function life_of(kind)
	if LIFE[kind] then return LIFE[kind] end
	local function alive(ms)
		local ok, yes = pcall(traces.alive, kind, ms)
		return ok and yes == true
	end
	local ms = 0
	while ms < 10000 and alive(ms) do ms = ms + 10 end
	local lo = max(0, ms - 10)
	while lo < ms and alive(lo) do lo = lo + 1 end
	LIFE[kind] = lo
	return lo
end

-- A trace leaves the layer: a ribbon's row lands now (lit from now); a streak's tick lights now.
local function drop_trace(tr, now_ms)
	if tr.kind == "ribbon" then
		S.hold[tr.key] = nil
		S.landed[tr.key] = now_ms
	elseif tr.kind == "streak" then
		S.lit[tr.key] = nil
	end
end

-- One trace's SVG, `age` ms into its flight, at its call's tick place { a, r } (units of the
-- drawing L names); nil once traces.alive says it ended, or if the traces module fails it.
local function trace_svg(tr, at, L, now_ms)
	local age = now_ms - tr.born - tr.delay
	local oka, alive = pcall(traces.alive, tr.kind, age)
	if not oka or alive ~= true then return nil end
	local g, s = L.g, L.s
	local tx, ty = L.ox + (g.cx + cos(at.a) * at.r) * s, L.oy + (g.cy + sin(at.a) * at.r) * s
	local ok, svg
	if tr.kind == "streak" then
		-- from the dark middle: traces.streak draws its own start round it, seeded by the call
		ok, svg = pcall(traces.streak, xy(L.ox + g.cx * s, L.oy + g.cy * s), xy(tx, ty), tr.seed, age)
	elseif tr.kind == "beam" then
		-- from just outside the tick, along its own direction
		ok, svg = pcall(traces.beam, xy(tx + cos(at.a) * g.wid * s, ty + sin(at.a) * g.wid * s), at.a,
			tr.seed, age, tr.failed)
	elseif tr.kind == "sparks" then
		ok, svg = pcall(traces.sparks, xy(tx, ty), at.a, tr.seed, age)
	else
		ok, svg = pcall(traces.ribbon, xy(tx, ty), xy(L.list_x, L.list_y), age, tr.failed)
	end
	if ok and type(svg) == "string" then return svg end
	return nil
end

local schedule_fly -- forward: the one host timer, below

-- The fly drawing: each trace in flight whose call has a tick place in the shown drawing (a
-- trace whose pane closed or whose call stopped leaves with it); under FLY_CAP, the oldest out
-- first (a ribbon that goes lands its row at once, without it).
local function fly_svg(L, places)
	local now_ms = tern.now()
	local W, H = floor(L.W + 0.5), floor(L.H + 0.5)
	-- data-: the layout it reckoned, for tests (the rings drawing's origin and scale, the list's
	-- top line). Sliced from the top left, so a unit stays a CSS px when the block's rows overstate
	-- its height (with `meet` the layer would shrink and move a tick's streak by a few px)
	local head = f('<svg xmlns="http://www.w3.org/2000/svg" class="rk-flysvg" viewBox="0 0 %d %d" width="%d" height="%d" preserveAspectRatio="xMinYMin slice" data-origin="%.2f %.2f" data-scale="%.4f" data-list="%.2f %.2f">',
		W, H, W, H, L.ox, L.oy, L.s, L.list_x, L.list_y)
	local keep, total = {}, #head + 6
	for _, tr in ipairs(S.fly) do
		local at = places[tr.key]
		local svg = (traces and at) and trace_svg(tr, at, L, now_ms) or nil
		if svg then
			table.insert(keep, { tr = tr, svg = svg })
			total = total + #svg
		else
			drop_trace(tr, now_ms)
		end
	end
	local first = 1
	while total > FLY_CAP and first <= #keep do
		total = total - #keep[first].svg
		drop_trace(keep[first].tr, now_ms)
		first = first + 1
	end
	local parts = { head }
	S.fly = {}
	for i = first, #keep do
		table.insert(S.fly, keep[i].tr)
		table.insert(parts, keep[i].svg)
	end
	table.insert(parts, "</svg>")
	schedule_fly()
	return table.concat(parts)
end

-- Whether the live parts are set up: the plugin's lines are in place in Claude Code or Codex, as
-- the saved record (record.json in the data folder) says once the setup page's "Add them" added
-- them: a record not put back, holding a line marked placed. The setup page's rings switch does
-- not count. Read at most once a second, so the line goes within a second of the lines going in,
-- at the next draw, and comes back once "Put everything back" takes them out.
local live_seen = { at = nil, value = false }
local function live_set_up()
	local now = tern.now()
	if live_seen.at and now - live_seen.at < 1000 then return live_seen.value end
	live_seen.at = now
	local value = false
	local data = S.ctx and S.ctx.data
	local ok, raw = pcall(tern.fs.read, (data or "") .. "/record.json", 4194304)
	if data and ok and type(raw) == "string" then
		local okd, rec = pcall(tern.json.decode, raw)
		if okd and type(rec) == "table" and rec.state ~= "back" and type(rec.changes) == "table" then
			for _, c in ipairs(rec.changes) do
				if type(c) == "table" and c.kind == "line" and c.placed == true then value = true end
			end
		end
	end
	live_seen.value = value
	return value
end

-- What the check of this machine (doctor.json in the data folder, else the host half's memory of
-- its answer, ctx.doctor_text) says is missing: "python" when
-- it found no Python (and so could not look for Claude Code or Codex: null there means "cannot
-- tell"), "agents" when it found a Python and neither agent (both exactly false), else nil. No
-- file yet, or one that cannot be read, is nil. Read at most once a second, as live_set_up.
local missing_seen = { at = nil, value = nil }
local function missing_part()
	local now = tern.now()
	if missing_seen.at and now - missing_seen.at < 1000 then return missing_seen.value end
	missing_seen.at = now
	local value = nil
	local data = S.ctx and S.ctx.data
	local ok, raw = pcall(tern.fs.read, (data or "") .. "/doctor.json", 65536)
	if not (data and ok and type(raw) == "string") then
		-- no doctor.json while nothing is set up: the answer the host half keeps in memory
		raw = S.ctx and S.ctx.doctor_text
		ok = type(raw) == "string" and raw ~= ""
	end
	if ok and type(raw) == "string" then
		local okd, found = pcall(tern.json.decode, raw)
		if okd and type(found) == "table" then
			if type(found.python) ~= "string" or found.python == "" then
				value = "python"
			elseif found.claude == false and found.codex == false then
				value = "agents"
			end
		end
	end
	missing_seen.value = value
	return value
end

-- The line over the rings until the live parts are set up, or nil once they are.
local function setup_line()
	if live_set_up() then return nil end
	local missing = missing_part()
	if missing == "python" then return NO_PYTHON_LINE end
	if missing == "agents" then return NO_AGENTS_LINE end
	return SETUP_LINE
end

-- <data>/private.json, optional: { "header": "...", "line": "..." }, each a line of plain words.
-- Both must be there for it to count; with no file, or a broken one, the header is the public one.
local function read_private(data)
	if not data then return nil end
	local ok, raw = pcall(tern.fs.read, data .. "/private.json", 65536)
	if not ok or type(raw) ~= "string" then return nil end
	local okd, d = pcall(tern.json.decode, raw)
	if not okd or type(d) ~= "table" then
		log("private.json does not decode: the public header stands")
		return nil
	end
	local head, line = words(d.header), words(d.line)
	if not head or not line then
		log("private.json needs a header and a line: the public header stands")
		return nil
	end
	return { header = clip(head, HEADER_CHARS), line = clip(line, HEADER_CHARS) }
end

local function view(cx)
	S.font_px, S.font_from = font_px_of(cx)
	do
		local cw = cell()
		local bw = block_px(cx)
		local said = f("layout: font_size %s (%s), cell %.2f px, %d cols x %.2f = %.1f px wide, %s",
			tostring(S.font_px), S.font_from, cw, tonumber(cx.cols) or 0, cw, bw, width_class(cx))
		if said ~= S.cell_said then S.cell_said = said log(said) end
	end
	local model = S.model
	local _, phone_rows, tool_rows = rows_fit(cx)
	local desk_kw, phone_kw = key_widths(cx)
	local desk_s, phone_s = drawing_scales(cx, model)
	-- the two rings drawings, each giving its calls' tick places; then the traces' layer over the
	-- whole tab, from the shown drawing's places (before the list, whose rows wait on its ribbons)
	local desk_places, phone_places = {}, {}
	local desk_svg = rings_svg(model, false, desk_s, desk_places)
	local phone_svg = rings_svg(model, true, phone_s, phone_places)
	local L = fly_layout(cx, model, desk_s, phone_s)
	local fly = el("div", { class = "rk-fly" },
		{ blob(cx, "fly", fly_svg(L, L.phone and phone_places or desk_places), "") })
	local head = S.header or { header = HEADER, line = HEADER_LINE }
	local stats = el("div", { class = "rk-stats" }, {
		el("div", { class = "title" }, {
			el("span", { class = "rk-head", text = head.header }),
			el("div", { class = "rk-head-line", text = head.line }),
		}),
		el("div", { class = "s" }, { el("div", { class = "k", text = "TOOL CALLS · 1 H" }),
			el("div", { class = "v", text = tostring(model.calls) }) }),
		el("div", { class = "s" }, { el("div", { class = "k", text = "TOKENS / MIN" }),
			el("div", { class = "v", text = tostring(floor(model.tokens / 60 + 0.5)) }) }),
		el("div", { class = "s" }, { el("div", { class = "k", text = "PANES" }),
			el("div", { class = "v", text = tostring(#model.rings) }) }),
	})
	local hist, top = hist_svg(model)
	local tools, ntools = tools_rows(model, tool_rows)
	local art = {
		el("div", { class = "rk-desk-art" }, { blob(cx, "desk", desk_svg, "rings") }),
		el("div", { class = "rk-phone-art" }, { blob(cx, "phone", phone_svg, "rings") }),
	}
	-- until the live parts are set up, one line over the top of the rings says so and names the
	-- setup page; it lies over the drawing, so the drawing's size does not change. With no Python,
	-- or no Claude Code and no Codex, the line names what is missing and the step that changes it.
	local said = setup_line()
	S.setup_said = said
	if said then
		table.insert(art, el("div", { class = "rk-setup", key = "setup-line", text = said }))
	end
	local ring = el("section", { class = "rk-pane rk-ring" }, {
		head_row("Events / Rings", "one ring per pane · each tick a tool call", "all tabs",
			f("%d panes · live", #model.rings)),
		el("div", { class = "rk-pb rk-art" }, art),
		-- the key under the rings, each box held at its drawing's height and its image with no
		-- alt, as the fly layer's
		el("div", { class = "rk-keybox rk-key-desk-box" .. key_pin(model, false, desk_kw) },
			{ blob(cx, "key", key_drawing(model, desk_kw, false), "") }),
		el("div", { class = "rk-keybox rk-key-phone-box" .. key_pin(model, true, phone_kw) },
			{ blob(cx, "key-phone", key_drawing(model, phone_kw, true), "") }),
	})
	local mini = el("section", { class = "rk-pane rk-mini" }, {
		el("div", { class = "rk-mg rk-stream" }, {
			el("div", { class = "k" }, { el("span", { text = "Stream / tail" }), el("span", { class = "rk-r", text = "live · all panes" }) }),
			el("div", { class = "rk-tail rk-tail-desk", key = "tail-desk" }, stream_rows(model, STREAM_KEEP, true)),
			el("div", { class = "rk-tail rk-tail-phone" }, stream_rows(model, phone_rows)),
		}),
		el("div", { class = "rk-mg rk-hist-box" }, {
			el("div", { class = "k" }, { el("span", { text = "Calls / minute" }), el("span", { class = "rk-r", text = "max " .. top }) }),
			el("div", { class = "rk-small" }, { blob(cx, "hist", hist, "calls per minute") }),
		}),
		el("div", { class = "rk-mg rk-tools" }, {
			el("div", { class = "k" }, { el("span", { text = "Tools / active" }), el("span", { class = "rk-r", text = tostring(ntools) }) }),
			el("div", { class = "rk-hbars" }, tools),
		}),
		el("div", { class = "rk-mg rk-heat-box" }, {
			el("div", { class = "k" }, { el("span", { text = "Pane × time" }), el("span", { class = "rk-r", text = "1 h" }) }),
			el("div", { class = "rk-small" }, { blob(cx, "heat", heat_svg(model), "pane by time") }),
		}),
	})
	-- a region's root node is never drawn, only its children: the outer div carries rk-root; the
	-- traces' layer is its last child, so it is drawn over the rings and the list
	return el("div", {}, { el("div", { class = "rk-root " .. width_class(cx) }, {
		stats,
		el("div", { class = "rk-grid" }, { ring, vitals_box(cx), mini }),
		fly,
	}) })
end

-- ---------------------------------------------------------------- refresh and render

local refresh -- forward

local function render_all()
	for pane, cx in pairs(S.blocks) do
		local ok = pcall(cx.render, cx)
		if not ok then S.blocks[pane], S.blobs[pane] = nil, nil end
	end
end

local function schedule_age(now)
	if S.age_timer then S.age_timer:cancel() S.age_timer = nil end
	local oldest = nil
	for _, r in ipairs(S.recs) do
		if not oldest or r.t < oldest then oldest = r.t end
	end
	if not oldest then return end
	local next_at = oldest + HOUR
	-- a call that runs with no end stops at 10 minutes: draw again then
	for _, p in ipairs(S.model and S.model.rings or {}) do
		for _, c in ipairs(p.running) do
			if c.kind ~= "shell" then next_at = min(next_at, c.t + RUN_S) end
		end
		-- "open for" moves on a quiet tab: draw again when a ring's age words next change (the
		-- next whole minute; each second in its first minute, "40 s"). Only the key's drawing
		-- changes then: no other drawing reads the clock, so its blob stays as it is, and nothing
		-- moves.
		local age = max(0, now - p.born)
		local step = age < 60 and 1 or 60
		-- `now` is whole seconds (os.time), so the words change at the first whole second past it
		next_at = min(next_at, -floor(-(p.born + (floor(age / step) + 1) * step)))
	end
	local ms = max(50, (next_at - now) * 1000 + 50)
	S.age_timer = tern.timer(ms, function()
		S.age_timer = nil
		refresh(false)
		render_all()
	end)
end

-- The traces a line starts, each once, from a line the host reads within
-- FRESH_S of its own time, never at the host's first read: a start line's streak, its tick lit
-- when the streak lands; an end line's beam, the sparks for a failed call and the ribbon 120 ms
-- later, its row held until the ribbon lands. An end whose call has no start line plays its
-- streak with its beam. With no traces module, none start.
local function add_trace(kind, key, seed, failed, delay)
	table.insert(S.fly, { kind = kind, key = key, seed = seed, failed = failed, born = tern.now(),
		delay = delay or 0 })
end

local function fresh(r, now)
	return traces ~= nil and TICK_KINDS[r.kind] and r.phased and now - r.t < FRESH_S
end

-- A start line after its own end line joins the finished call and flies nothing: its
-- end already played the streak with its beam.
local function take_starts(gained, now)
	local ended = nil -- "<pane>|<id>" -> its end line's place in the file, read once if needed
	for _, r in ipairs(gained) do
		local key = call_key(r)
		if r.phase == "start" and r.id and fresh(r, now) and not ended then
			ended = {}
			for _, e in ipairs(S.recs) do
				if e.phase == "end" and e.id then ended[call_key(e)] = e.n end
			end
		end
		if r.phase == "start" and fresh(r, now) and not S.flown["start|" .. key]
			and not (r.id and ended[key] and ended[key] < r.n) then
			S.flown["start|" .. key] = r.t
			add_trace("streak", key, r.id or key, false)
			S.lit[key] = tern.now() + IN_MS
		end
	end
end

local function take_ends(gained, now, model)
	for _, r in ipairs(gained) do
		local c = (r.phase == "end" and fresh(r, now)) and model.call_of[r] or nil
		if c and not S.flown["end|" .. c.key] then
			S.flown["end|" .. c.key] = r.t
			local failed = c.state == "fail"
			local seed = c.id or c.key
			if not c.start then add_trace("streak", c.key, seed, false) end
			add_trace("beam", c.key, seed, failed)
			if failed then add_trace("sparks", c.key, seed, true) end
			-- the ribbon's 120 ms wait is its own (traces.luau: its age counts from the end)
			add_trace("ribbon", c.key, seed, failed)
			S.hold[c.key] = true
		end
	end
end

-- The traces that ended leave (traces.alive), with what each one held (drop_trace); lit ticks and
-- lit rows past their time, and line marks older than two minutes, are forgotten.
local function settle(now)
	local now_ms = tern.now()
	local keep = {}
	for _, tr in ipairs(S.fly) do
		local ok, alive = false, false
		if traces then ok, alive = pcall(traces.alive, tr.kind, now_ms - tr.born - tr.delay) end
		if ok and alive == true then table.insert(keep, tr) else drop_trace(tr, now_ms) end
	end
	S.fly = keep
	for key, at in pairs(S.lit) do
		if at <= now_ms then S.lit[key] = nil end
	end
	for key, at in pairs(S.landed) do
		if now_ms - at >= LIT_MS then S.landed[key] = nil end
	end
	for k, t in pairs(S.flown) do
		if t < now - 120 then S.flown[k] = nil end
	end
	-- a glide past its life (traces.alive) is drawn no more: the rings stand still at their places
	if S.glide and (not traces or now_ms - S.glide.at >= life_of("glide")) then S.glide = nil end
end

-- The one host timer of the motion: set for the next moment something the traces hold changes
-- (a streak lands and its tick lights, a ribbon lands its row, a lit row goes quiet, the last
-- trace ends), it draws once then and sets itself for the next; with nothing in flight and no lit
-- tick or row waiting, none is set. The motion itself is CSS, never a timer per frame.
schedule_fly = function()
	if S.fly_timer then S.fly_timer:cancel() S.fly_timer = nil end
	local now_ms = tern.now()
	local next_ms = nil
	local function at(ms)
		if ms > now_ms and (not next_ms or ms < next_ms) then next_ms = ms end
	end
	for _, tr in ipairs(S.fly) do at(tr.born + tr.delay + life_of(tr.kind)) end
	for _, ms in pairs(S.lit) do at(ms) end
	for _, ms in pairs(S.landed) do at(ms + LIT_MS) end
	-- the close glide's end: the drawing without its classes
	if S.glide and traces then at(S.glide.at + life_of("glide")) end
	if not next_ms then return end
	S.fly_timer = tern.timer(max(10, next_ms - now_ms + 10), function()
		S.fly_timer = nil
		refresh()
		render_all()
	end)
end

-- The close glide starts: when a ring goes because its pane closed (not open any more; a
-- ring that leaves for no line in the hour, or a calls file written anew, glides nothing), each
-- ring that now has a smaller number glides there from its number before. Never at the host's
-- first read. A second close while one glides starts a new glide from the places just drawn.
local function note_glide(first)
	local slots = {}
	for i, p in ipairs(S.model.rings) do slots[p.pane] = i end
	local was = S.order
	S.order = { slots = slots, count = #S.model.rings }
	if first or not was or not S.model.open or not traces or type(traces.glide) ~= "function" then
		return
	end
	local closed = false
	for pane in pairs(was.slots) do
		if not slots[pane] and not S.model.open[pane] then closed = true end
	end
	if not closed then return end
	local from, any = {}, false
	for pane, i in pairs(slots) do
		local old = was.slots[pane]
		if old and old > i then from[pane], any = old, true end
	end
	if any then S.glide = { at = tern.now(), from = from, count = was.count } end
end

-- Reads the calls file and the born record and builds the model. A tick is white while its call
-- runs, from the files alone, once its streak has landed.
refresh = function()
	local now = os.time()
	local gained = read_calls()
	local first = not S.read_once
	S.read_once = true
	age_out(now)
	S.born = read_born()
	if not S.hues_read and S.ctx and S.ctx.data then
		S.hues_read = true
		read_hues()
	end
	settle(now)
	if not first then take_starts(gained, now) end
	S.model = build_model(now)
	save_hues()
	note_glide(first)
	if not first then take_ends(gained, now, S.model) end
	schedule_age(now)
	schedule_fly()
end

-- A pane closed with no event (Tern's own `tern close` raises none): while a rings tab is
-- open the host looks at the open panes every 2 s and draws again only when the set changed, so a
-- still tab stays still.
local function pane_key()
	local live = live_panes()
	return live and set_key(live) or nil, live
end

-- The kept panes, from Tern's own listing: every block `tern ls --json` lists that has no live
-- program is open with its program ended. One short Python run through the plugin's own
-- helpers/append.py (its tern_program and run_cut: the call cut whole at its time limit, leaving
-- no process behind), -B so nothing is written into the plugin's folder, cut at 4 s inside and at
-- LIST_MS by Tern; it runs only when the live set changes, a pane's program ends, a pane closes,
-- and every KEPT_TICKS pane watches while a pane is kept (a `tern close` of a kept pane raises no
-- event). With no Python in ctx.paths, or no answer, S.kept stays as it is.
local HELPERS = "/helpers"
local LIST_MS = 5000
local KEPT_TICKS = 5 -- 10 s at the 2 s pane watch
local LIST_PY = table.concat({
	"import json, sys",
	"sys.path.insert(0, sys.argv[1])",
	"import append",
	"p = append.tern_program()",
	"out = append.run_cut([p, 'ls', '--json'], 4) if p else None",
	"d = json.loads(out) if out else None",
	"ids = None if not isinstance(d, dict) else [str(b.get('id')) for s in d.get('sessions') or []"
		.. " for t in s.get('tabs') or [] for b in t.get('blocks') or []]",
	"print(json.dumps(ids))",
}, "\n")

local function took_listing(stdout)
	local ok, ids = pcall(tern.json.decode, stdout or "")
	if not ok or type(ids) ~= "table" or #ids == 0 then return false end
	-- Tern's own listing answered (the rings block itself is always in it): from now on a pane
	-- missing from the open set may give its hue back, and a pane whose hue the record holds and
	-- this listing does not (closed while Tern was down, or since) drops out of it now
	S.listed = true
	local listed = {}
	for _, id in ipairs(ids) do
		local k = str(id)
		if k then listed[k] = true end
	end
	for id in pairs(S.hue) do
		if not listed[id] then S.hue[id], S.hue_dirty = nil, true end
	end
	save_hues()
	local live = live_panes()
	if not live then return false end
	local kept = {}
	for _, id in ipairs(ids) do
		local k = str(id)
		if k and not live[k] then kept[k] = true end
	end
	local changed = set_key(kept) ~= set_key(S.kept)
	S.kept = kept
	-- the listing is the truth about which panes are open: the next look at the live set folds in
	-- only the panes that leave it after this one (open_panes), so no older look puts back a pane
	-- this listing found closed
	S.pane_key, S.live = set_key(live), live
	return changed
end

list_kept = function()
	local paths = S.ctx and S.ctx.paths
	if not paths or type(paths.python) ~= "string" then return end
	if S.listing then S.relist = true return end
	S.listing, S.relist, S.kept_ticks = true, false, 0
	local argv = { paths.python, "-I", "-B", "-c", LIST_PY, tern.plugin.dir .. HELPERS }
	local ok, err = pcall(tern.process.run, argv, { timeout_ms = LIST_MS }, function(res)
		S.listing = false
		local changed = res and res.status == 0 and took_listing(res.stdout)
		if debug_on() then log("kept panes " .. set_key(S.kept) .. (changed and " (changed)" or "")) end
		if changed then
			refresh(false)
			render_all()
		end
		if S.relist then list_kept() end
	end)
	if not ok then
		S.listing = false
		log("the pane listing did not start: " .. tostring(err))
	end
end

-- A pane's program ended: it stays in the open set until Tern's listing says whether its pane
-- closed with it or stays open (a pane that closed goes at that answer).
local function program_ended(pane)
	local paths = S.ctx and S.ctx.paths
	if pane == nil or not paths or type(paths.python) ~= "string" then return end
	S.kept[tostring(pane)] = true
	list_kept()
end

local function watch_panes()
	if S.pane_timer then return end
	S.pane_timer = tern.timer(2000, function()
		S.pane_timer = nil
		if next(S.blocks) == nil then return end
		local key = pane_key()
		-- the setup line follows doctor.json and the record with no other event: "Check again" on
		-- the setup page, or the lines going in, redraws the tab at this watch
		local said_now = setup_line()
		if said_now ~= S.setup_said then render_all() end
		if key and key ~= S.pane_key then
			-- a pane that left the live set with no event stays until the listing's answer (the
			-- refresh's open_panes folds it into the kept ones): a closed one goes then, a kept one
			-- stays, and its ring never blinks out
			refresh()
			render_all()
			list_kept()
		elseif next(S.kept) ~= nil then
			S.kept_ticks = S.kept_ticks + 1
			if S.kept_ticks >= KEPT_TICKS then list_kept() end
		end
		watch_panes()
	end)
end

function M.render()
	-- for the vitals: draw the rings tab again with what it has
	if not S.model then refresh(false) end
	render_all()
end

-- ---------------------------------------------------------------- the shell lines

local function pane_title(pane)
	local ok, list = pcall(tern.pane.list)
	if ok and type(list) == "table" then
		for _, p in ipairs(list) do
			if tostring(p.pane) == tostring(pane) then return p.title end
		end
	end
	return nil
end

local function agent_pane(pane)
	-- a Claude or Codex pane ticks from its own hooks; its program ending is not a shell run
	local key = tostring(pane)
	for i = #S.recs, 1, -1 do
		local r = S.recs[i]
		if r.pane == key and (r.kind == "claude" or r.kind == "codex") then return true end
	end
	return false
end

-- The shell's lines go through helpers/append.py one at a time, in the order the events came, so
-- a command's end line never lands before its start line (they join by pane plus order).
local function write_next()
	if S.writing then return end
	local job = table.remove(S.writes, 1)
	if not job then return end
	S.writing = true
	local argv = { job.python, "-I", tern.plugin.dir .. HELPERS .. "/append.py", S.calls, "--fill-tab" }
	local ok, err = pcall(tern.process.run, argv, { stdin = job.line, timeout_ms = 10000 }, function(res)
		S.writing = false
		if res.status ~= 0 then log("append.py ended " .. tostring(res.status) .. " " .. tostring(res.stderr)) end
		refresh()
		render_all()
		write_next()
	end)
	if not ok then
		S.writing = false
		log("append.py did not start: " .. tostring(err))
		write_next()
	end
end

-- The command's first 60 characters (never a whole command)
local function first60(line)
	if type(line) ~= "string" or line == "" then return tern.json.null end
	local cut = utf8.offset(line, 61)
	return cut and string.sub(line, 1, cut - 1) or line
end

-- A shell pane's command: its start line at `command_started`, its end line at `command_finished`
-- (ok only for status 0, secs from took_ms at one decimal), each with the tool `Run` and the
-- command as its arg, no id (started fires once per command in the host half with cwd, line and
-- pane; finished carries status, line and took_ms). Only with a Python in ctx.paths.
local function on_command(ev, phase)
	local paths = S.ctx and S.ctx.paths
	if not paths or type(paths.python) ~= "string" then return end
	if ev == nil or ev.pane == nil then return end
	if S.blocks[tostring(ev.pane)] then return end
	if agent_pane(ev.pane) then return end
	local obj = {
		t = os.time(), pane = ev.pane, tab = tern.json.null, title = pane_title(ev.pane) or tern.json.null,
		project = tern.json.null, kind = "shell", phase = phase, tool = "Run", arg = first60(ev.line),
	}
	if phase == "end" then
		obj.tokens = tern.json.null
		obj.ok = ev.status == 0
		local ms = num(ev.took_ms)
		obj.secs = ms and floor(ms / 100 + 0.5) / 10 or tern.json.null
	end
	table.insert(S.writes, { python = paths.python, line = tern.json.encode(obj) })
	write_next()
end

-- ---------------------------------------------------------------- the halves

function M.host(ctx)
	S.ctx = ctx
	S.log_path = ctx.data .. "/rings-log.txt"
	S.calls = ctx.data .. "/calls.jsonl"
	S.header = read_private(ctx.data)
	refresh(false)
	tern.block.define(BLOCK, {
		init = function(cx, args, saved)
			S.blocks[tostring(cx.pane)] = cx
			S.open_font[tostring(cx.pane)] = open_font_of(args)
			refresh(false)
			S.pane_key, S.live = pane_key()
			watch_panes()
			list_kept() -- a pane kept open before this tab opened
			return {}
		end,
		view = function(state, cx)
			S.blocks[tostring(cx.pane)] = cx
			if not S.model then refresh() end
			-- a host loaded again (`tern plugin reload`) draws a block it never ran init for: the
			-- pane watch starts here too, or a `tern close` (no event) is never seen
			watch_panes()
			local ok, node = pcall(function()
				-- a test's switch: with <data>/rings-debug and <data>/rings-fail there, the draw fails
				if debug_on() and tern.fs.exists(S.ctx.data .. "/rings-fail") then
					error("a made-up failure, asked for by rings-fail")
				end
				return view(cx)
			end)
			if not ok then
				-- the raw error, with its file and line, goes to the log only; the tab says one plain
				-- sentence
				log("view failed: " .. tostring(node))
				return { main = tern.ui.col({ tern.ui.text(DRAW_FAILED) }) }
			end
			return { main = node }
		end,
		title = function(state) return "rings" end,
		-- the push by `tern send <the rings block> keys t`, straight to the host half
		key = function(state, key, cx)
			S.blocks[tostring(cx.pane)] = cx
			refresh(true)
			render_all()
			return false
		end,
		-- the push through the window half: a block event with act "tick"
		event = function(state, ev, cx)
			if ev and (ev.act == "tick" or ev.act == "closed") then
				refresh(true)
				render_all()
			end
			-- a closed pane may be a kept one, which the live set never held
			if ev and ev.act == "closed" then list_kept() end
		end,
		-- a new width may change the layout (width_class)
		resize = function(state, cols, rows, cx)
			pcall(cx.render, cx)
		end,
	})
	if ctx.vitals and type(ctx.vitals.on_change) == "function" then
		pcall(ctx.vitals.on_change, function() render_all() end)
	end
	tern.on("command_started", function(ev) on_command(ev, "start") end)
	tern.on("command_finished", function(ev) on_command(ev, "end") end)
	tern.on("pane_exited", function(ev)
		if ev and ev.pane ~= nil then
			S.blocks[tostring(ev.pane)], S.blobs[tostring(ev.pane)] = nil, nil
			-- its ring stays while its pane is open: Tern's listing settles it
			program_ended(ev.pane)
		end
		refresh(false)
		render_all()
	end)
	log("host start: calls " .. tostring(S.calls) .. ", paths " .. tostring(ctx.paths ~= nil)
		.. ", lines " .. tostring(#S.recs) .. ", header " .. (S.header and "private" or "public"))
end

-- ---------------------------------------------------------------- the rings tab after a restart

-- Turning the plugin off ends every open rings block, because its block type is gone: the pane
-- prints "no block type ai-event-rings.rings on this host", its program ends with status 1, and
-- Tern shows its own exit sheet. Turning it on again loads the plugin, but Tern never starts an
-- ended block again by itself, and its own Restart starts the block with the exit sheet still
-- over it. So at each load of the window half (a plugin reload, or a window opening), once the
-- host half's block type is Ready, the window asks Tern's own listing for rings blocks with an
-- exit status, and puts a new rings block in each one's place, in the same tab, then closes the
-- ended one. Nothing of Tern's notice is hidden: the ended pane goes, and a live one stands where
-- it stood. A rings block that runs is never touched. Only with a Python in ctx.paths.
-- Two waits carry it. First a window timer waits for ctx.paths to name a Python (see revive):
-- the window half's timer can stall, but its looks count calls, not time, so a stall only delays
-- them, and ctx.paths itself arrives on the same kind of timer (window.luau's doctor.json watch,
-- whose first, untimed read sets it at once when the file is already there). Then each try's wait
-- is the listing's own, a sleep inside its Python (argv[3] seconds), and a try that finds the
-- block type not Ready yet starts the next listing from its callback, REVIVE_TRIES in all.
local REVIVE_WAIT_S = "1"
local REVIVE_TRIES = 10
local REVIVE_LIST_MS = 8000
local REVIVE_PY = table.concat({
	"import json, sys, time",
	"sys.path.insert(0, sys.argv[1])",
	"time.sleep(float(sys.argv[3]))",
	"import append",
	"p = append.tern_program()",
	"out = append.run_cut([p, 'ls', '--json'], 4) if p else None",
	"d = json.loads(out) if out else None",
	"ids = None if not isinstance(d, dict) else [str(b.get('id')) for s in d.get('sessions') or []"
		.. " for t in s.get('tabs') or [] for b in t.get('blocks') or []"
		.. " if b.get('program') == sys.argv[2] and b.get('exited') is not None]",
	"print(json.dumps(ids))",
}, "\n")

local function kind_ready(cx)
	local ok, types = pcall(function() return cx.session:block_types() end)
	if not ok or type(types) ~= "table" then return false end
	for _, t in ipairs(types) do
		if t.kind == KIND then return true end
	end
	return false
end

-- The window half keeps Tern's own font_size in the store for the host half's layout, read from
-- its settings each time the rings tab is opened and at each pane focus (record.luau's gate
-- drops the write while the plugin is not set up). It returns the size it read, or nil.
local function keep_font(cx)
	local ok, v = pcall(function() return cx.settings:get("font_size") end)
	v = ok and tonumber(v) or nil
	if not v then return nil end
	local okk, was = pcall(tern.kv.get, FONT_KEY)
	if not okk or tonumber(was) ~= v then pcall(tern.kv.set, FONT_KEY, v) end
	return v
end

-- The rings block's open arguments: Tern's font_size, as the list of strings init reads.
local function open_args(font)
	if not font then return {} end
	return { "font_size=" .. tostring(font) }
end

-- An ended rings block is replaced by a new one opened with the same arguments as the rings
-- command's, so it keeps the open size before any choice.
local function replace_ended(cx, pane)
	local okt, tab = pcall(function() return cx.session:tab_of(pane) end)
	if not okt or tab == nil then return end
	local okf, was = pcall(function() return cx.session:focused() end)
	local okn, new = pcall(cx.new_block, cx, KIND, open_args(keep_font(cx)), "split",
		{ target = pane, focus = false })
	if not okn or new == nil then
		log("the ended rings block " .. tostring(pane) .. " was not replaced: " .. tostring(new))
		return
	end
	pcall(function() cx.layout:close(pane) end)
	if okf and was == pane then pcall(function() cx.layout:focus(new) end) end
	log("the ended rings block " .. tostring(pane) .. " replaced by " .. tostring(new) .. " in tab " .. tostring(tab))
end

-- At a fresh start the machine check answers a few seconds after the window half loads (about
-- 3.3 s at most in a spare), so revive first waits for ctx.paths to name a Python: one look every
-- PATHS_GAP_MS, PATHS_LOOKS in all.
local PATHS_GAP_MS = 500
local PATHS_LOOKS = 40

local function revive(ctx, tries, looks)
	local paths = ctx.paths
	if not paths or type(paths.python) ~= "string" then
		looks = looks or PATHS_LOOKS
		if looks > 1 then
			pcall(tern.timer, PATHS_GAP_MS, function() revive(ctx, tries, looks - 1) end)
		else
			log("revive: no Python named after " .. tostring(PATHS_LOOKS * PATHS_GAP_MS) .. " ms")
		end
		return
	end
	local argv = { paths.python, "-I", "-B", "-c", REVIVE_PY, tern.plugin.dir .. HELPERS, KIND, REVIVE_WAIT_S }
	local ok, err = pcall(tern.process.run, argv, { timeout_ms = REVIVE_LIST_MS }, function(res, cx)
		if not cx or not res or res.status ~= 0 then return end
		if not kind_ready(cx) then
			if tries > 1 then revive(ctx, tries - 1) end
			return
		end
		local okd, ids = pcall(tern.json.decode, res.stdout or "")
		if not okd or type(ids) ~= "table" then return end
		for _, id in ipairs(ids) do
			local pane = tonumber(id)
			if pane then replace_ended(cx, pane) end
		end
	end)
	if not ok then log("the rings listing did not start: " .. tostring(err)) end
end


function M.window(ctx)
	S.log_path = type(ctx.data) == "string" and (ctx.data .. "/rings-window-log.txt") or nil
	log("window start: python " .. tostring(ctx.paths ~= nil and type(ctx.paths.python) == "string"))
	revive(ctx, REVIVE_TRIES)
	pcall(tern.on, "focus", function(_ev, cx) if cx then keep_font(cx) end end)
	-- An open rings tab comes to the front (cx.layout:focus shows its tab); with none, a new tab
	-- holds one. A rings pane whose block has ended (Tern's card over it, as after the plugin was
	-- removed) counts as none: a new rings tab opens and the ended pane closes. Tern's pane listing
	-- gives a plugin block no exit status in a window, but an ended block has no surface to read.
	tern.command({ id = "rings", title = "Open the rings tab", run = function(cx)
		local font = keep_font(cx)
		local live, gone = nil, {}
		local ok, panes = pcall(function() return cx.session:panes() end)
		if ok and type(panes) == "table" then
			for _, p in ipairs(panes) do
				if type(p) == "table" and p.block == KIND then
					local oks, tree = pcall(function()
						return cx.session:surface(p.pane, { as = "text", depth = 0, nodes = 1, max_chars = 64 })
					end)
					local dead = p.exited ~= nil or (type(p.error) == "string" and p.error ~= "")
						or (oks and tree == nil)
					if dead then
						table.insert(gone, p.pane)
					elseif not live then
						live = p.pane
					end
				end
			end
		end
		if live then
			local okf, errf = pcall(function() cx.layout:focus(live) end)
			log("open the rings tab: " .. (okf and "brought to the front " or "front failed ")
				.. tostring(live) .. ((not okf) and (": " .. tostring(errf)) or ""))
			return
		end
		local okn, made = pcall(cx.new_block, cx, KIND, open_args(font), "tab")
		if okn and made then
			for _, pane in ipairs(gone) do pcall(function() cx.layout:close(pane) end) end
		end
		log("open the rings tab: " .. (okn and ("opened " .. tostring(made)) or ("failed: " .. tostring(made)))
			.. (#gone > 0 and (", ended panes closed " .. table.concat(gone, " ")) or ""))
	end })
	-- a closed pane's ring goes at once: the host hears a process end, not a pane closed,
	-- so the window passes the close on to the rings block as a block event; it runs nothing
	tern.on("pane_closed", function(ev, cx)
		if not cx then return end
		local ok, panes = pcall(function() return cx.session:panes() end)
		if not ok or type(panes) ~= "table" then return end
		for _, p in ipairs(panes) do
			if p.block == KIND then
				pcall(function() cx.session:event(p.pane, { ev = "action", id = "main", act = "closed" }) end)
			end
		end
	end)
end

M.KIND = KIND
return M
