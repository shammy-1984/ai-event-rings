-- AI Event Rings: the vitals box inside the rings tab.
--
-- What it shows: only the rows the person picked on the setup page, kept in the plugin's own
-- store under the key `rows` (tern.kv). None ships filled in: with no row picked the box says so
-- and names the setup page. Each row is { name, kind, path }: kind is "disk" (a disk by its
-- path), "share" (a network share by its path), "gpu" (the graphics card) or "reading" (an entry
-- another program on this machine writes into readings.json under the row's name).
-- A row's number comes from <data>/readings.json, one entry per name (a reading row's name there
-- is its path, every other row's its own name):
--   { <name> = { value, unit, read = <epoch s>, total, series = { { t, percent } }, mem_used,
--                mem_total, shape = "ring" | "bar", pane } }
-- written by helpers/vitals_helper.py (a disk, a share, the graphics card), by the plugin's own
-- status line (the readings "context" and "week") or by another program, each through a
-- temporary file and a rename. Each kind draws as the look's own vitals do: a reading of shape
-- "ring" as the context ring, any other reading as one week-use bar, the graphics card as its
-- 10-minute graph with its memory, a disk or a share as its free-space bar. A reading older than
-- OLD_S, or kept after a failed read, shows the time it was read. A row with no source on this
-- machine is hidden and says why in plain words; "no reading yet" means a reading is coming.
-- The context and week readings are coming once the setup page placed the plugin's own status
-- line (record.json, read only, holds its "status_line" change as placed): it writes them at the
-- first message in a Tern pane.
--
-- Host half (M.host): its own timer runs helpers/vitals_helper.py with the Python the machine
-- check found (ctx.paths.python, read at each run), cut at its time limit, for the picked rows of
-- the three kinds it reads; a second, light timer notices a change of the picked rows, the
-- readings, the reader's reasons (vitals-state.json), the machine check (doctor.json) or the
-- setup page's record (record.json) and asks the rings block to draw again. Nothing here ever waits on a reading: M.draw draws from what is
-- there. The stop: with no row picked (as "Put everything back" leaves the store), no reader
-- starts, and a run that was under way when the last row went has its readings.json taken out
-- when it ends, so nothing it wrote stays in the data folder.
--
-- Window half (M.window): a test command, registered only while the marker file
-- `vitals-test-mode` sits in the data folder (only a test writes it), hidden from the command
-- list. It reads `vitals-test-in.json` ({ n, rows }) and puts its rows in the store, then writes
-- `vitals-test-out.json` ({ n, rows } as the store holds them). The marker also makes the reader
-- run every few seconds.
--
-- For the rings block:
--   M.draw(box)       the vitals panel as an SVG fragment (a <g>), laid out 660 by 318 CSS px and
--                     scaled to fit box = { x, y, w, h } in the rings SVG's own units. With
--                     box.phone, a column instead: box.w by box.h CSS px drawn at 1:1.
--   M.on_change(fn)   fn() runs (under pcall) each time what the panel shows may have changed: new
--                     rows picked, a new readings file. The block calls its cx:render() there.
--                     M.version() counts those changes.
local tern = tern or require("tern")

local M = {}

local f = string.format
local WATCH_MS = 2000 -- the picked rows, the readings, the reader's reasons, the machine check
local FIRST_MS = 2000 -- the first reading, after the plugin loads
local PERIOD_MS = 30000 -- between readings
local TEST_PERIOD_MS = 4000 -- between readings while the test marker sits in the data folder
local HELPER_MS = 20000 -- the reader's cut
local OLD_S = 120 -- a reading older than this shows the time it was read
local SERIES_S = 600 -- the graphics card's graph: the last 10 minutes
local DISK_HOT = 0.85 -- a free-space bar turns hot at this share used
local BAR_HOT = 60 -- a week-use bar turns hot at this percent
local ROWS_KEY = "rows"
local TEST_MARK = "vitals-test-mode"
local NONE = "no reading yet"
local READ_KINDS = { disk = true, share = true, gpu = true } -- the kinds the reader reads
-- Why a row is hidden, or has no number, in plain words. A whole line is the row's name, then
-- one of these; the walk names the context row "This chat's context".
local WHY = {
	own_line = "hidden, because your own status line stays.",
	no_week = "hidden, this account reports no week limit.",
	no_writer = "hidden, nothing on this machine writes this reading yet.",
	no_card = "no NVIDIA card found, so this row is hidden.",
	no_python = "hidden, the vitals need a Python and none was found.",
	missing = "not found on this machine.",
	no_answer = "did not answer.",
}
local CALLED = { context = "This chat's context" }
-- the box's words with no row picked
local EMPTY_HEAD = "No vitals rows picked yet."
local EMPTY_HOW = "Pick them on the setup page's Live parts, under Vitals: pick your rows (Tern's"
	.. " command list, then AI Event Rings: Open setup)."
local KINDS = { disk = true, share = true, gpu = true, reading = true }
local W, H = 660, 318 -- the vitals pane in the desk's rings tab
-- A character's width at size px is px * char_em, where char_em is handed in with the box by the
-- rings tab, which holds the measured cell; S.char_em keeps the last one handed in.

-- colors: the theme's tokens where the theme has one
local LINE = "rgba(255,255,255,0.075)" -- --line
local CELL = "rgba(16,16,20,0.42)"
local MUTED = "#aaa49f" -- --t4
local SOFT = "#9a948f"
local T2 = "#cfc9c4" -- --t2
local WHITE = "#ffffff" -- --ink
local ACCENT = "#ff6a3d" -- --accent
local WARN = "#ffb25c" -- --warn
local BAD = "#ff485c" -- --bad
local DONUT_TEXT = "#f3efec" -- --ansi15
local HOT_TOP = "#ff7a8a" -- --ansi9
local DISK_LOW = "#6b625d"
local GPU_LINE = "#ffd29a" -- --ansi11
local COL_TRACK = "rgba(255,255,255,0.06)"
local TRACK = "rgba(255,255,255,0.09)"
local FONT = "JetBrains Mono, monospace"

local S = {
	data = nil, ctx = nil, listeners = {}, version = 0, sig = nil, log = {},
	running = false, runs = 0, test = false,
	char_em = nil, -- a character's width per px of its size, from the last box drawn
}

local function log(text)
	table.insert(S.log, os.date("!%Y-%m-%dT%H:%M:%SZ") .. " " .. text)
	if #S.log > 200 then table.remove(S.log, 1) end
	if S.data then pcall(tern.fs.write, S.data .. "/vitals-log.txt", table.concat(S.log, "\n") .. "\n") end
end

local function read_json(path, max)
	if not path then return nil end
	local ok, raw = pcall(tern.fs.read, path, max or 1048576)
	if not ok or type(raw) ~= "string" then return nil end
	local okd, v = pcall(tern.json.decode, raw)
	if okd and type(v) == "table" then return v, raw end
	return nil
end

local function changed(why)
	S.version = S.version + 1
	for _, fn in ipairs(S.listeners) do
		local ok, err = pcall(fn)
		if not ok then log("a redraw failed: " .. tostring(err)) end
	end
end

function M.on_change(fn)
	table.insert(S.listeners, fn)
end

function M.version()
	return S.version
end

-- ------------------------------------------------------------------ the rows

local function plain(v, n)
	if type(v) == "number" then v = tostring(v) end
	if type(v) ~= "string" then return nil end
	v = v:gsub("[%c%s]+", " "):gsub("^ ", ""):gsub(" $", "")
	if v == "" then return nil end
	if not utf8.len(v) then v = v:gsub("[\128-\255]", "?") end
	if n and (utf8.len(v) or #v) > n then v = v:sub(1, (utf8.offset(v, n + 1) or (#v + 1)) - 1) end
	return v
end

-- The picked rows, in the store's order: each { name, kind, path }. A row that is not one of the
-- four kinds, or has no name, is left out (and named in the log once).
local function picked_rows()
	local ok, rows = pcall(tern.kv.get, ROWS_KEY)
	if not ok or type(rows) ~= "table" then return {} end
	local out = {}
	for _, r in ipairs(rows) do
		local name = type(r) == "table" and plain(r.name, 40) or nil
		local kind = type(r) == "table" and r.kind or nil
		if name and type(kind) == "string" and KINDS[kind] then
			table.insert(out, { name = name, kind = kind, path = plain(r.path, 120) })
		elseif not S.said_bad then
			S.said_bad = true
			log("a row in the store is not drawn: it needs a name and a kind of disk, share, gpu or reading")
		end
	end
	return out
end

-- ------------------------------------------------------------------ the host half

local function marked(data)
	local ok, yes = pcall(tern.fs.exists, data .. "/" .. TEST_MARK)
	return ok and yes == true
end

-- One run of the reader for the picked rows of the kinds it reads, with the Python the machine
-- check found; none while one still runs, none with no such row or no Python yet.
local function start_reading()
	if S.running then return end
	local rows = {}
	for _, r in ipairs(picked_rows()) do
		if READ_KINDS[r.kind] then table.insert(rows, r) end
	end
	if #rows == 0 then return end
	local paths = S.ctx and S.ctx.paths
	local python = type(paths) == "table" and paths.python or nil
	if type(python) ~= "string" then
		if not S.said_python then
			S.said_python = true
			log("no Python yet: the reader waits")
		end
		return
	end
	S.said_python = false
	S.running = true
	S.runs = S.runs + 1
	local n, began = S.runs, tern.now()
	local argv = { python, "-I", "-B", tern.plugin.dir .. "/helpers/vitals_helper.py", S.data }
	local input = tern.json.encode({ rows = tern.json.array(rows) })
	local ok, err = pcall(tern.process.run, argv, { stdin = input, timeout_ms = HELPER_MS }, function(res)
		S.running = false
		log(f("run %d ends: status %s, timed out %s, %d ms, rows %d", n, tostring(res.status),
			tostring(res.timed_out), math.floor(tern.now() - began), #rows))
		if #picked_rows() == 0 then
			-- every row went while it ran (the way back): what it wrote does not stay
			local okr = pcall(tern.fs.remove, S.data .. "/readings.json")
			log("run " .. n .. ": no row picked now, readings.json taken out " .. tostring(okr))
		end
		changed("reading")
	end)
	if not ok then
		S.running = false
		log("run " .. n .. " did not start: " .. tostring(err))
	end
end

local function tick()
	tern.timer(S.test and TEST_PERIOD_MS or PERIOD_MS, tick) -- armed first: a slow run never moves the next
	start_reading()
end

local function watch()
	tern.timer(WATCH_MS, watch)
	local okr, rows = pcall(tern.kv.get, ROWS_KEY)
	local parts = { okr and tern.json.encode(rows or {}) or "" }
	for _, name in ipairs({ "readings.json", "vitals-state.json", "doctor.json", "record.json" }) do
		local okf, raw = pcall(tern.fs.read, S.data .. "/" .. name, 1048576)
		table.insert(parts, okf and raw or "")
	end
	local sig = tern.sha256(table.concat(parts, "|"))
	if sig ~= S.sig then
		local first = S.sig == nil
		S.sig = sig
		if not first then changed("watch") end
	end
end

function M.host(ctx)
	S.data, S.ctx = ctx.data, ctx
	S.test = marked(ctx.data)
	log("host start: rows " .. #picked_rows() .. ", test " .. tostring(S.test))
	tern.timer(FIRST_MS, tick)
	tern.timer(WATCH_MS, watch)
end

-- ------------------------------------------------------------------ the window half

-- The test command (see the top of this file); nothing else runs in the window half.
function M.window(ctx)
	if not marked(ctx.data) then return end
	tern.command({ id = "vitals-test", title = "Vitals test", icon = "puzzle",
		available = function(_cx) return false end,
		run = function(_cx)
			local out = {}
			local ok, err = pcall(function()
				local req = read_json(ctx.data .. "/vitals-test-in.json") or {}
				out.n = req.n
				if type(req.rows) == "table" then tern.kv.set(ROWS_KEY, tern.json.array(req.rows)) end
				out.rows = tern.kv.get(ROWS_KEY)
			end)
			if not ok then out.err = tostring(err) end
			pcall(tern.fs.write, ctx.data .. "/vitals-test-out.json", tern.json.encode(out, true) .. "\n")
		end })
end

-- ------------------------------------------------------------------ the drawing

local function n1(x) return f("%.1f", x) end

local function esc(s)
	s = tostring(s or "")
	return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&#39;"))
end

-- the first n characters (UTF-8, so a "·" is never split), with an ellipsis when cut
local function cut(s, n)
	s = tostring(s or "")
	local len = utf8.len(s) or #s
	if len <= n then return s end
	local stop = utf8.offset(s, n) or (#s + 1)
	return s:sub(1, stop - 1) .. "…"
end

local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

-- The time a number was read: HH:MM today, else "24 Nov 16:02".
local function at(t)
	t = tonumber(t)
	if not t then return "" end
	local d, now = os.date("*t", math.floor(t)), os.date("*t")
	local hm = f("%02d:%02d", d.hour, d.min)
	if d.year == now.year and d.yday == now.yday then return hm end
	return f("%d %s %s", d.day, MONTHS[d.month], hm)
end

local function text(x, y, s, size_px, fill, extra)
	return f('<text x="%s" y="%s" font-family="%s" font-size="%s" fill="%s"%s>%s</text>',
		n1(x), n1(y), FONT, tostring(size_px), fill, extra or "", esc(s))
end

local function head(out, x, y, w, left, right, cls)
	table.insert(out, text(x + 10, y + 17, left:upper(), 9.5, MUTED, ' letter-spacing="1.14" class="' .. cls .. '-k"'))
	if right and right ~= "" then
		table.insert(out, text(x + w - 10, y + 17, right:upper(), 9.5, MUTED,
			' letter-spacing="1.14" text-anchor="end"'))
	end
end

local function readings()
	return read_json(S.data and (S.data .. "/readings.json"), 1048576) or {}
end

local function doctor()
	return read_json(S.data and (S.data .. "/doctor.json"), 65536)
end

-- The reader's reasons for the rows it could not read, by row name.
local function reasons()
	local st = read_json(S.data and (S.data .. "/vitals-state.json"), 262144)
	return st and type(st.rows) == "table" and st.rows or {}
end

-- Whether the setup page placed the plugin's own status line and has not put it back.
local function line_placed()
	local rec = read_json(S.data and (S.data .. "/record.json"), 1048576)
	if type(rec) ~= "table" or rec.state == "back" or type(rec.changes) ~= "table" then return false end
	for _, c in ipairs(rec.changes) do
		if type(c) == "table" and c.kind == "status_line" and c.placed == true then return true end
	end
	return false
end

local function good(e)
	return type(e) == "table" and tonumber(e.value) ~= nil
end

-- What one picked row shows, from the readings, the reader's reasons and the machine check:
--   { row, group = "ring" | "bar" | "gpu" | "disk", e = <its entry> or nil,
--     old = <the time it was read> when it is old or kept after a failed read,
--     why = <the short reason> and long = <the row's name and the reason> when it is hidden }
-- With neither e nor why, a reading is coming.
local function row_view(row, rd, st, doc, placed)
	local key = row.kind == "reading" and (row.path or row.name) or row.name
	local e = good(rd[key]) and rd[key] or nil
	local v = { row = row, e = e }
	local machine = type(doc) == "table" and doc or nil
	if row.kind == "reading" then
		local ring = (e and e.shape == "ring") or (not e and key == "context")
		v.group = ring and "ring" or "bar"
		if not e then
			if machine and machine.status_line == true and (key == "context" or key == "week") then
				v.why = WHY.own_line
			elseif key == "week" and good(rd.context) then
				v.why = WHY.no_week
			elseif placed and (key == "context" or key == "week") then
				v.why = nil -- the plugin's status line writes it at the first message: coming
			else
				v.why = WHY.no_writer
			end
		end
	else
		v.group = row.kind == "gpu" and "gpu" or "disk"
		local fail = type(st[row.name]) == "table" and st[row.name] or nil
		if row.kind == "gpu" and ((machine and machine.nvidia == false) or (fail and fail.why == "none")) then
			v.why, v.e = WHY.no_card, nil
		elseif machine and machine.python == nil and machine.python_path == nil then
			v.why, v.e = WHY.no_python, nil
		elseif not e and fail then
			v.why = fail.why == "missing" and WHY.missing or WHY.no_answer
		elseif e and fail and (tonumber(fail.at) or 0) >= (tonumber(e.read) or 0) then
			v.old = at(e.read)
		end
	end
	if v.e and not v.old and (tonumber(v.e.read) or 0) < os.time() - OLD_S then v.old = at(v.e.read) end
	if v.why then v.long = (CALLED[key] or row.name) .. ": " .. v.why end
	return v
end

local GROUPS = { "ring", "bar", "gpu", "disk" } -- the look's order: context, usage, card, disks

-- The views grouped by drawing, in the look's order, only the groups that have a row.
local function grouped(rows)
	local rd, st, doc, placed = readings(), reasons(), doctor(), line_placed()
	local by = {}
	for _, row in ipairs(rows) do
		local v = row_view(row, rd, st, doc, placed)
		by[v.group] = by[v.group] or {}
		table.insert(by[v.group], v)
	end
	local out = {}
	for _, id in ipairs(GROUPS) do
		if by[id] then table.insert(out, { id = id, views = by[id] }) end
	end
	return out
end

local function split(views)
	local shown, hidden = {}, {}
	for _, v in ipairs(views) do table.insert(v.why and hidden or shown, v) end
	return shown, hidden
end

local function gib(bytes) return (tonumber(bytes) or 0) / 1073741824 end

local function size(bytes)
	local g = gib(bytes)
	if g >= 1024 then return n1(g / 1024) .. " TB" end
	return f("%d GB", math.floor(g + 0.5))
end

local function k_tokens(n)
	n = tonumber(n) or 0
	if n >= 1000 then return f("%dk", math.floor(n / 1000 + 0.5)) end
	return tostring(math.floor(n))
end

-- An amount in its own unit: tokens as "61k", bytes as "212 GB", else the number and the unit.
local function amount(n, unit)
	if unit == "tokens" then return k_tokens(n) end
	if unit == "B" then return size(n) end
	local s = (math.abs(n - math.floor(n)) < 0.05) and tostring(math.floor(n + 0.5)) or n1(n)
	local u = plain(unit, 12)
	return s .. (u and (u == "%" and "%" or (" " .. u)) or "")
end

-- A reading's share of its whole, 0 to 1: of its total, else a percent, else nil.
local function share_of(e)
	local v, total = tonumber(e.value), tonumber(e.total)
	if not v then return nil end
	if total and total > 0 then return math.max(0, math.min(1, v / total)) end
	if e.unit == "%" then return math.max(0, math.min(1, v / 100)) end
	return nil
end

-- The ring number the rings tab gives the reading's pane ("01"), or nil.
local function ring_no(e, numbers)
	if type(numbers) ~= "table" or e.pane == nil then return nil end
	local no = tonumber(numbers[tostring(e.pane)] or numbers[tonumber(e.pane) or -1])
	return no and f("%02d", math.floor(no)) or nil
end

local function mono_w(s, px, ls)
	return (utf8.len(s) or #s) * (px * S.char_em + (ls or 0))
end

local function gradients()
	return "<defs>"
		.. f('<linearGradient id="vt-g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s"/>'
			.. '<stop offset="1" stop-color="%s"/></linearGradient>', WARN, ACCENT)
		.. f('<linearGradient id="vt-g-hot" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s"/>'
			.. '<stop offset="1" stop-color="%s"/></linearGradient>', HOT_TOP, BAD)
		.. f('<linearGradient id="vt-d" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="%s"/>'
			.. '<stop offset="1" stop-color="%s"/></linearGradient>', DISK_LOW, WARN)
		.. f('<linearGradient id="vt-d-hot" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="%s"/>'
			.. '<stop offset="1" stop-color="%s"/></linearGradient>', DISK_LOW, BAD)
		.. f('<linearGradient id="vt-gpuf" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s"'
			.. ' stop-opacity="0.55"/><stop offset="1" stop-color="%s" stop-opacity="0"/></linearGradient>',
			WARN, WARN)
		.. "</defs>"
end

-- The graphics card's graph: x is time over the last 10 minutes, y the load, 0 at the bottom.
local function graph(out, series, gx, gy, gw, gh)
	local now = os.time()
	local pts = {}
	for _, p in ipairs(type(series) == "table" and series or {}) do
		local t, v = type(p) == "table" and tonumber(p[1]), type(p) == "table" and tonumber(p[2])
		if t and v and t >= now - SERIES_S and t <= now + 5 then
			table.insert(pts, { gx + math.min(1, (t - (now - SERIES_S)) / SERIES_S) * gw,
				gy + gh - math.max(0, math.min(100, v)) / 100 * gh })
		end
	end
	if #pts < 2 then return end
	local d = {}
	for i, p in ipairs(pts) do table.insert(d, (i == 1 and "M" or "L") .. n1(p[1]) .. " " .. n1(p[2])) end
	local line = table.concat(d, " ")
	table.insert(out, f('<path class="vt-gpu-area" d="%s L%s %s L%s %sZ" fill="url(#vt-gpuf)"/>',
		line, n1(pts[#pts][1]), n1(gy + gh), n1(pts[1][1]), n1(gy + gh)))
	table.insert(out, f('<path class="vt-gpu-line" d="%s" fill="none" stroke="%s" stroke-width="1.2"/>',
		line, GPU_LINE))
end

local function vram(e)
	local used, total = tonumber(e and e.mem_used), tonumber(e and e.mem_total)
	if not used or not total then return "VRAM " .. NONE end
	used, total = used / 1024, total / 1024
	local t = (math.abs(total - math.floor(total + 0.5)) < 0.05) and f("%d", math.floor(total + 0.5)) or n1(total)
	return f("VRAM %s / %s GB", n1(used), t)
end

-- Words cut into lines of at most n characters, at spaces where it can.
local function wrap(s, n)
	local lines, line = {}, ""
	for word in s:gmatch("%S+") do
		if line == "" then
			line = word
		elseif (utf8.len(line) or #line) + 1 + (utf8.len(word) or #word) <= n then
			line = line .. " " .. word
		else
			table.insert(lines, line)
			line = word
		end
	end
	if line ~= "" then table.insert(lines, line) end
	for i, l in ipairs(lines) do lines[i] = cut(l, n) end
	return lines
end

-- The box with no row picked: it says so and names the setup page, wrapped to the box's width.
local function draw_empty(out, x, y, w, px)
	local n = math.max(12, math.floor((w - 20) / (px * S.char_em)))
	local ty = y + 22
	for _, l in ipairs(wrap(EMPTY_HEAD, n)) do
		table.insert(out, text(x + 10, ty, l, px + 1, T2, ' class="vt-empty"'))
		ty = ty + (px + 1) * 1.6
	end
	ty = ty + px * 0.4
	for _, l in ipairs(wrap(EMPTY_HOW, n)) do
		table.insert(out, text(x + 10, ty, l, px, MUTED, ' class="vt-empty-how"'))
		ty = ty + px * 1.6
	end
end

-- ------------------------------------------------------------------ the four drawings

-- Each drawing is one section function (out, x, y, w, h, views, m, numbers) for a cell of the
-- desk's grid or a section of the column, with m the sizes of the one or the other: the look's
-- own desk panel (DESK) and its phone column (PHONE), in CSS px.
local DESK = {
	l = 10, r = 10, head_y = 17, why_px = 10, why_lh = 15, more_px = 10,
	ring = { cx = 45, cy = 63, r = 17 * 70 / 44, sw = 4.5 * 70 / 44, pc = 15, pc_dy = 5.2, tx = 96,
		who = 12, who_weight = "", who_dy = -12, of = 11, of_dy = 5, none = 11 },
	bar = { top = 28, foot = 52, w = 22, gap = 10, pc = 13, pc_dy = 16, none = 9, name = 10.5,
		name_dy = 30, at = 9.5, at_dy = 43 },
	gpu = { top = 30, foot = 28, vram_dy = 12, at = 9.5 },
	disk = { top = 40, pitch = 19, label = 10, bar_x = 68, free_w = 56, at = 9.5, at_w = 40, none = 10 },
}
local PHONE = {
	l = 18, r = 14, head_y = 15.5, why_px = 9.5, why_lh = 14, more_px = 9.5,
	ring = { cx = 40, cy = 44, r = 17, sw = 4.5, pc = 9.5, pc_dy = 3.5, tx = 72, who = 10.5,
		who_weight = ' font-weight="700"', who_dy = -10.5, of = 9.5, of_dy = 4, none = 9.5, h = 73 },
	bar = { top = 28, height = 56, w = 16, gap = 4, pc = 11, pc_dy = 14, none = 8.5, name = 9.5,
		name_dy = 28, at = 8.5, at_dy = 41, h = 126 },
	gpu = { top = 28, foot = 24, vram_dy = 10, at = 8.5, min = 92 },
	disk = { top = 33, pitch = 16, label = 10, bar_x = 36, free_w = 48, at = 8.5, at_w = 30, none = 9.5 },
}

local function sec_head(out, x, y, w, m, left, right, cls, right_cls)
	table.insert(out, text(x + m.l, y + m.head_y, left:upper(), 9.5, MUTED,
		' letter-spacing="1.14" class="' .. cls .. '-k"'))
	if right and right ~= "" then
		table.insert(out, text(x + w - m.r, y + m.head_y, right:upper(), 9.5, MUTED,
			' letter-spacing="1.14" text-anchor="end"' .. (right_cls and (' class="' .. right_cls .. '"') or "")))
	end
end

local function why_wrap(v, w, m)
	return wrap(v.long, math.max(12, math.floor((w - m.l - m.r) / (m.why_px * S.char_em))))
end

local function why_height(hidden, w, m)
	local n = 0
	for _, v in ipairs(hidden) do n = n + #why_wrap(v, w, m) end
	return n * m.why_lh
end

-- The hidden rows' lines, each its name and why, wrapped to the width; the y under them.
local function why_lines(out, x, y, w, hidden, m)
	for _, v in ipairs(hidden) do
		for _, l in ipairs(why_wrap(v, w, m)) do
			y = y + m.why_lh
			table.insert(out, text(x + m.l, y - (m.why_lh - m.why_px) / 2, l, m.why_px, MUTED, ' class="vt-why"'))
		end
	end
	return y
end

-- A reading of shape "ring": the look's context ring, its percent, the row's name with its pane's
-- ring number, and the amount of its total.
local function sec_ring(out, x, y, w, _h, views, m, numbers)
	local shown, hidden = split(views)
	local v = shown[1]
	sec_head(out, x, y, w, m, (v or views[1]).row.name, v and v.old or "", "vt-ctx", "vt-ctx-at")
	local ty = y + m.head_y + 6
	if v then
		local R = m.ring
		local cx, cy = x + R.cx, y + R.cy
		table.insert(out, f('<circle cx="%s" cy="%s" r="%s" fill="none" stroke="%s" stroke-width="%s"/>',
			n1(cx), n1(cy), n1(R.r), TRACK, n1(R.sw)))
		local share = v.e and share_of(v.e)
		if share then
			local circ = 2 * math.pi * R.r
			table.insert(out, f('<circle class="vt-ctx-arc" cx="%s" cy="%s" r="%s" fill="none" stroke="%s" '
				.. 'stroke-width="%s" stroke-dasharray="%s %s" transform="rotate(-90 %s %s)"/>',
				n1(cx), n1(cy), n1(R.r), ACCENT, n1(R.sw), n1(share * circ), n1(circ), n1(cx), n1(cy)))
			table.insert(out, text(cx, cy + R.pc_dy, f("%d%%", math.floor(share * 100 + 0.5)), R.pc, DONUT_TEXT,
				' font-weight="500" text-anchor="middle" class="vt-ctx-pc"'))
		end
		if v.e then
			local no = ring_no(v.e, numbers)
			local who = (no and (no .. " · ") or "") .. v.row.name
			local room = math.max(4, math.floor((w - m.r - R.tx) / (R.who * S.char_em)))
			table.insert(out, text(x + R.tx, cy + R.who_dy, cut(who, room), R.who, WHITE,
				R.who_weight .. ' class="vt-ctx-who"'))
			local total = tonumber(v.e.total)
			local of = amount(tonumber(v.e.value), v.e.unit)
			if total then of = of .. " of " .. amount(total, v.e.unit) end
			table.insert(out, text(x + R.tx, cy + R.of_dy, cut(of, math.max(4, math.floor((w - m.r - R.tx)
				/ (R.of * S.char_em)))), R.of, T2, ' class="vt-ctx-of"'))
		else
			table.insert(out, text(x + R.tx, cy + 4, NONE, R.none, MUTED, ' class="vt-ctx"'))
		end
		ty = cy + R.r + R.sw / 2 + 4
		if #shown > 1 then
			ty = ty + m.why_lh
			table.insert(out, text(x + m.l, ty - 4, f("and %d more", #shown - 1), m.more_px, MUTED, ' class="vt-more"'))
		end
	end
	why_lines(out, x, ty, w, hidden, m)
end

-- Any other reading: one week-use bar a row, its percent, its name and the time it was read.
local function sec_bar(out, x, y, w, h, views, m, _numbers)
	local shown, hidden = split(views)
	sec_head(out, x, y, w, m, #views == 1 and views[1].row.name or "Usage", "", "vt-use")
	local B = m.bar
	local ty = y + m.head_y + 6
	if #shown > 0 then
		local n = math.min(#shown, 8)
		local cw = (w - m.l - m.r - B.gap * (n - 1)) / n
		local top = y + B.top
		local bottom = B.height and (top + B.height) or (y + h - B.foot - why_height(hidden, w, m))
		for i = 1, n do
			local v = shown[i]
			local mid = x + m.l + (i - 1) * (cw + B.gap) + cw / 2
			local bw = math.min(B.w, cw - 2)
			local x0, x1 = mid - bw / 2, mid + bw / 2
			table.insert(out, f('<path d="M%s %sL%s %sL%s %sL%s %sL%s %sZ" fill="%s"/>', n1(x0), n1(top + 4),
				n1(x0 + 4), n1(top), n1(x1), n1(top), n1(x1), n1(bottom), n1(x0), n1(bottom), COL_TRACK))
			local share = v.e and share_of(v.e)
			local cls = ' text-anchor="middle" class="vt-acc"'
			if share then
				local pct = share * 100
				local grad = pct >= BAR_HOT and "vt-g-hot" or "vt-g"
				local yf = bottom - (bottom - top) * share
				if yf <= top + 4 then
					table.insert(out, f('<path class="vt-acc-bar" d="M%s %sL%s %sL%s %sL%s %sL%s %sZ" fill="url(#%s)"/>',
						n1(x0), n1(top + 4), n1(x0 + 4), n1(top), n1(x1), n1(top), n1(x1), n1(bottom), n1(x0),
						n1(bottom), grad))
				elseif pct > 0 then
					table.insert(out, f('<rect class="vt-acc-bar" x="%s" y="%s" width="%s" height="%s" fill="url(#%s)"/>',
						n1(x0), n1(yf), n1(bw), n1(bottom - yf), grad))
				end
				table.insert(out, text(mid, bottom + B.pc_dy, f("%d%%", math.floor(pct + 0.5)), B.pc, WHITE, cls))
			elseif v.e then
				table.insert(out, text(mid, bottom + B.pc_dy, cut(amount(tonumber(v.e.value), v.e.unit),
					math.max(3, math.floor((cw + B.gap) / (B.pc * S.char_em)))), B.pc, WHITE, cls))
			else
				table.insert(out, text(mid, bottom + B.pc_dy, cut(NONE, math.max(3, math.floor((cw + B.gap)
					/ (B.none * S.char_em)))), B.none, MUTED, cls))
			end
			table.insert(out, text(mid, bottom + B.name_dy, cut(v.row.name, math.max(3, math.floor((cw + B.gap)
				/ (B.name * S.char_em)))), B.name, T2, ' text-anchor="middle" class="vt-acc-name"'))
			if v.e and v.e.read then
				-- a time from an earlier day ("24 Nov 16:02") wider than its bar's room shows its day alone
				local when = at(v.e.read)
				if mono_w(when, B.at) > cw + B.gap - 4 then when = when:match("^(%d+ %a+) ") or when end
				table.insert(out, text(mid, bottom + B.at_dy, when, B.at, MUTED,
					' text-anchor="middle" class="vt-acc-at"'))
			end
		end
		ty = bottom + B.at_dy + 4
	end
	why_lines(out, x, ty, w, hidden, m)
end

-- The graphics card: its load at the head's right, the graph of the last 10 minutes, its memory.
local function sec_gpu(out, x, y, w, h, views, m, _numbers)
	local v = views[1]
	local G = m.gpu
	local pc = v.e and f("%d%%", math.floor((tonumber(v.e.value) or 0) + 0.5)) or (v.why and "" or NONE)
	local room = math.max(6, math.floor((w - m.l - m.r - mono_w(pc, 9.5, 1.14) - 10) / (9.5 * S.char_em + 1.14)))
	sec_head(out, x, y, w, m, cut(v.row.name .. " / 10 min", room), "", "vt-gpu")
	if v.why then
		local _shown, hidden = split(views)
		why_lines(out, x, y + m.head_y + 6, w, hidden, m)
		return
	end
	table.insert(out, text(x + w - m.r, y + m.head_y, pc, 9.5, MUTED,
		' letter-spacing="1.14" text-anchor="end" class="vt-gpu-pc"'))
	if v.old then
		table.insert(out, text(x + w - m.r - 6 - mono_w(pc, 9.5, 1.14), y + m.head_y, v.old, G.at, MUTED,
			' text-anchor="end" class="vt-gpu-at"'))
	end
	graph(out, v.e and v.e.series, x + m.l, y + G.top, w - m.l - m.r, h - G.top - G.foot)
	table.insert(out, text(x + m.l, y + h - G.vram_dy, vram(v.e), 10, SOFT, ' class="vt-vram"'))
end

-- A disk or a share a line: its name, the bar of the share used, its free space; a row with no
-- number says why at the right, or under the lines when that does not fit.
local function sec_disk(out, x, y, w, h, views, m, _numbers)
	sec_head(out, x, y, w, m, "Disk", "free", "vt-disk")
	local D = m.disk
	-- the bars start after the longest name, up to 16 characters, and never before the look's own
	local longest = 0
	for _, v in ipairs(views) do longest = math.max(longest, utf8.len(v.row.name) or #v.row.name) end
	local bar_x = math.max(D.bar_x, m.l + math.min(16, longest) * D.label * S.char_em + 8)
	-- the read times' room: the look's, or the widest time shown (one from an earlier day is longer)
	local at_w = D.at_w
	for _, v in ipairs(views) do
		if v.old then at_w = math.max(at_w, mono_w(v.old, D.at) + 6) end
	end
	local under = {}
	local fit = math.max(1, math.floor((h - D.top - 4) / D.pitch) + 1)
	local lines = 0
	for i, v in ipairs(views) do
		local inline = not v.why or (utf8.len(v.why) or #v.why) * D.none * S.char_em <= w - bar_x - m.r
		if not inline then
			table.insert(under, v)
		elseif lines < fit then
			lines = lines + 1
			local cy = y + D.top + (lines - 1) * D.pitch
			if lines == fit and i < #views then
				table.insert(out, text(x + m.l, cy + 3.5, f("and %d more", #views - i + 1), D.label, MUTED, ' class="vt-more"'))
				break
			end
			table.insert(out, text(x + m.l, cy + 3.5, cut(v.row.name, math.max(3, math.floor((bar_x - m.l - 6)
				/ (D.label * S.char_em)))), D.label, SOFT, ' class="vt-disk-name"'))
			if v.why then
				table.insert(out, text(x + w - m.r, cy + 3.5, v.why, D.none, MUTED, ' text-anchor="end" class="vt-why"'))
			elseif v.e then
				local total, free = tonumber(v.e.total) or 0, tonumber(v.e.value) or 0
				local used = total > 0 and math.max(0, math.min(1, (total - free) / total)) or 0
				local bx0, bx1 = x + bar_x, x + w - D.free_w - (v.old and at_w or 0)
				table.insert(out, f('<rect class="vt-disk-bar" x="%s" y="%s" width="%s" height="6" fill="%s"/>',
					n1(bx0), n1(cy - 3), n1(bx1 - bx0), TRACK))
				if used > 0 then
					table.insert(out, f('<rect class="vt-disk-used" x="%s" y="%s" width="%s" height="6" fill="url(#%s)"/>',
						n1(bx0), n1(cy - 3), n1((bx1 - bx0) * used), used >= DISK_HOT and "vt-d-hot" or "vt-d"))
				end
				table.insert(out, text(x + w - m.r, cy + 3.5, v.e.unit == "B" and size(free) or amount(free, v.e.unit),
					10, SOFT, ' text-anchor="end" class="vt-disk-free"'))
				if v.old then
					table.insert(out, text(x + w - D.free_w, cy + 3.5, v.old, D.at, MUTED, ' text-anchor="end" class="vt-disk-at"'))
				end
			else
				table.insert(out, text(x + w - m.r, cy + 3.5, NONE, D.none, MUTED, ' text-anchor="end" class="vt-disk-none"'))
			end
		end
	end
	why_lines(out, x, y + D.top + math.max(0, lines - 1) * D.pitch + 6, w, under, m)
end

local SECTIONS = { ring = sec_ring, bar = sec_bar, gpu = sec_gpu, disk = sec_disk }

-- The desk's grid: one group fills the panel, two share it side by side, three or four take the
-- look's four cells, one pixel of line between them.
local function draw_desk(out, groups, numbers)
	table.insert(out, f('<rect x="0" y="0" width="%d" height="%d" fill="%s"/>', W, H, LINE))
	local cells
	if #groups == 1 then
		cells = { { 0, 0, W, H } }
	elseif #groups == 2 then
		local cw = (W - 1) / 2
		cells = { { 0, 0, cw, H }, { cw + 1, 0, cw, H } }
	else
		local cw, ch = (W - 1) / 2, (H - 1) / 2
		cells = { { 0, 0, cw, ch }, { cw + 1, 0, cw, ch }, { 0, ch + 1, cw, ch }, { cw + 1, ch + 1, cw, ch } }
	end
	for _, c in ipairs(cells) do
		table.insert(out, f('<rect x="%s" y="%s" width="%s" height="%s" fill="%s"/>', n1(c[1]), n1(c[2]),
			n1(c[3]), n1(c[4]), CELL))
	end
	for i, g in ipairs(groups) do
		local c = cells[i]
		SECTIONS[g.id](out, c[1], c[2], c[3], c[4], g.views, DESK, numbers)
	end
end

-- The column (the phone, or a desk column too narrow for the panel): the groups stacked at 1:1,
-- a pixel of line between them; the graphics card takes the height the others leave.
local function draw_column(out, w, h, groups, numbers)
	local m = PHONE
	local heights, fixed = {}, 0
	for i, g in ipairs(groups) do
		local _shown, hidden = split(g.views)
		local extra = why_height(hidden, w, m)
		local hh
		if g.id == "ring" then
			hh = (#hidden == #g.views) and (m.head_y + 10 + extra) or (m.ring.h + extra)
		elseif g.id == "bar" then
			hh = (#hidden == #g.views) and (m.head_y + 10 + extra) or (m.bar.h + extra)
		elseif g.id == "disk" then
			hh = m.disk.top + #g.views * m.disk.pitch + extra
		elseif g.views[1].why then
			hh = m.head_y + 10 + extra
		end
		heights[i] = hh
		fixed = fixed + (hh or 0) + 1
	end
	local y = 0
	for i, g in ipairs(groups) do
		local hh = heights[i] or math.max(m.gpu.min, h - fixed)
		if i > 1 then
			table.insert(out, f('<rect x="0" y="%s" width="%s" height="1" fill="%s"/>', n1(y), n1(w), LINE))
			y = y + 1
		end
		SECTIONS[g.id](out, 0, y, w, hh, g.views, m, numbers)
		y = y + hh
	end
end

-- ------------------------------------------------------------------ the phone's stacked column

-- On the phone the box is one column at the phone's own CSS px, drawn at 1:1: the picked rows'
-- sections (PHONE's sizes), or the words with no row picked, 18 px in at the left and 14 px at
-- the right.
local P_L, P_R = PHONE.l, PHONE.r

-- The vitals panel as one SVG fragment for box = { x, y, w, h } of the rings SVG: the desk's
-- panel (W by H) scaled to fit; or, with box.column (the desk's column too narrow for the panel)
-- or box.phone, the column drawn at 1:1 in box.w by box.h, its words at the phone's sizes.
-- box.char_em is a character's width per px of its size. box.numbers (the rings' pane numbers)
-- names the ring of a reading's pane.
function M.draw(box)
	box = box or {}
	local bx, by = tonumber(box.x) or 0, tonumber(box.y) or 0
	local bw, bh = tonumber(box.w) or W, tonumber(box.h) or H
	S.char_em = tonumber(box.char_em) or S.char_em or 0.6
	local phone = box.phone == true
	local column = phone or box.column == true
	local k = column and 1 or math.min(bw / W, bh / H)
	local rows = picked_rows()
	local out = {}
	table.insert(out, f('<g class="vitals%s" transform="translate(%s %s) scale(%s)" data-rows="%d">',
		phone and " vt-phone" or (column and " vt-column" or ""), n1(bx), n1(by), f("%.4f", k), #rows))
	local w, h = column and bw or W, column and bh or H
	if #rows > 0 then
		table.insert(out, gradients())
		if column then
			draw_column(out, w, h, grouped(rows), box.numbers)
		else
			draw_desk(out, grouped(rows), box.numbers)
		end
		table.insert(out, "</g>")
		return table.concat(out)
	end
	if not phone then
		-- the desk draws its own head; the phone's "Vitals" head is the rings block's own line
		table.insert(out, f('<rect x="0" y="0" width="%d" height="%d" fill="%s"/>', w, h, LINE))
		table.insert(out, f('<rect x="0" y="0" width="%d" height="%d" fill="%s"/>', w, h, CELL))
		head(out, 0, 0, w, "Vitals", "", "vt-head")
	end
	local x = phone and (P_L - 10) or 0
	local iw = phone and (w - P_L - P_R + 20) or w
	local px = column and 9.5 or 11
	draw_empty(out, x, phone and 6 or 18, iw, px)
	table.insert(out, "</g>")
	return table.concat(out)
end

-- For tests: what the panel draws from, as plain values.
function M.snapshot()
	local views = {}
	for _, g in ipairs(grouped(picked_rows())) do
		for _, v in ipairs(g.views) do
			table.insert(views, { name = v.row.name, group = g.id, why = v.long, old = v.old, read = v.e ~= nil })
		end
	end
	return { rows = picked_rows(), views = views, runs = S.runs, version = S.version }
end

return M
