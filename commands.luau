-- commands.luau: the plugin's commands, window half only.
--
--   open-setup  "Open setup" in Tern's command list: shows the setup tab, or brings an open one
--               to the front, never a second one.
--   frame       lights the orange frame on each pane whose chat waits on the person.
--   tick        hands one call's tick to the rings tab.
--
-- `frame` and `tick` are run by the live lines through Tern's control channel
-- (`tern ctl plugins run plugin.ai-event-rings.<command>`). They are not listed in the command
-- list (`available` answers false), and the control channel still runs them.
--
-- The control channel passes no arguments, so a command reads what it needs from the calls file,
-- `<plugin data>/calls.jsonl`, which the live lines append to. A reader skips a partial last line.
--
--   frame: the frame lines, {"t", "pane", "kind": "frame", "frame": "on" | "off"}. For each pane
--          the newest frame line wins, so two panes waiting at once both light, a pane goes off at
--          its next line, and a line that lost a race to another line still counts.
--   tick:  the newest line only, a call line (kind claude, codex or shell) with its pane and an
--          optional "count" (1 to 99, else 1); it hands (pane, count) to the rings part.
--
-- Each takes only a pane number (a whole number, a pane this window has now) and a count, or a
-- pane number and "on" or "off". Anything else is dropped with no error shown: no notice,
-- nothing run, opened or typed, nothing in the input used as a path or a command. Every verdict
-- goes into `<plugin data>/commands-log.jsonl` (the last 100).
--
-- The frame lights a pane by its place, `.tn-stage > section.tn-pane:nth-of-type(K)`, K the
-- pane's place in `cx.session:panes()`. The stage keeps one section per pane of every tab, in the
-- order `cx.session:panes()` lists them, the shown tab's drawn and the others' `.off` with a zero
-- box; so K counts across tabs, and a lit pane in a hidden tab draws when its tab shows. The
-- sheet is frame.css with `section.tn-pane.look-lit` written per lit place, installed as
-- `frame-lit`, and made again when a pane or tab opens or closes (the places move).
local tern = tern or require("tern")

local M = {}

local SHEET = "frame-lit"
local MARK = "section%.tn%-pane%.look%-lit"
local MAX_PANE = 9007199254740991 -- 2^53 - 1: the largest whole number a JSON double keeps exact
local MAX_COUNT = 99
local LOG_KEEP = 100
local CALL_KINDS = { claude = true, codex = true, shell = true }
local RINGS_KIND = "ai-event-rings.rings"
local SETUP_KIND = "ai-event-rings.setup"

local state = {
	data = nil, -- the plugin's data folder
	rings = nil, -- the rings module, when it loaded
	template = nil, -- frame.css's text
	lit = {}, -- pane id -> true, from the last read of the frame lines
	log = {},
	n = 0, -- this VM's verdicts so far, so a reader can tell a new one from an old one
}

local function note(rec)
	state.n = state.n + 1
	rec.n = state.n
	rec.at = os.time()
	table.insert(state.log, tern.json.encode(rec))
	while #state.log > LOG_KEEP do
		table.remove(state.log, 1)
	end
	pcall(tern.fs.write, state.data .. "/commands-log.jsonl", table.concat(state.log, "\n") .. "\n")
end

-- The calls file's complete lines (a partial last line is skipped), oldest first.
local function complete_lines()
	local ok, text = pcall(tern.fs.read, state.data .. "/calls.jsonl")
	if not ok or type(text) ~= "string" then return {} end
	local whole = string.match(text, "^(.*)\n") or ""
	local out = {}
	for line in string.gmatch(whole, "[^\n]+") do
		table.insert(out, line)
	end
	return out
end

local function decode(line)
	local ok, value = pcall(tern.json.decode, line)
	if ok and type(value) == "table" then return value end
	return nil
end

-- The panes this window has now: id -> place in `cx.session:panes()`.
local function places(cx)
	local ok, list = pcall(function() return cx.session:panes() end)
	local out = {}
	if ok and type(list) == "table" then
		for k, p in ipairs(list) do
			if type(p) == "table" and type(p.pane) == "number" then out[p.pane] = k end
		end
	end
	return out
end

-- A pane number, or nil and why it was dropped.
local function pane_of(value, known)
	if type(value) ~= "number" then return nil, "pane is not a number" end
	if value ~= value or value < 1 or value > MAX_PANE or value ~= math.floor(value) then
		return nil, "pane is out of range"
	end
	if not known[value] then return nil, "no such pane in this window" end
	return value, nil
end

local function count_of(value)
	if value == nil then return 1, nil end
	if type(value) ~= "number" or value ~= value or value ~= math.floor(value) then
		return nil, "count is not a whole number"
	end
	if value < 1 or value > MAX_COUNT then return nil, "count is out of range" end
	return value, nil
end

-- One frame line: (pane, "on" | "off") or nil and why.
local function frame_of(line, known)
	if not string.find(line, "frame", 1, true) then return nil, nil, "not a frame line" end
	local obj = decode(line)
	if not obj then return nil, nil, "not one JSON object" end
	if obj.kind ~= "frame" then return nil, nil, "not a frame line" end
	local pane, why = pane_of(obj.pane, known)
	if not pane then return nil, nil, why end
	if obj.frame ~= "on" and obj.frame ~= "off" then return nil, nil, "frame is not on or off" end
	return pane, obj.frame, nil
end

local function sheet_for(known)
	local template = state.template or ""
	local parts = { "/* ai-event-rings frame-lit: made by commands.luau */\n" }
	local order = {}
	for pane in pairs(state.lit) do
		if known[pane] then table.insert(order, known[pane]) end
	end
	table.sort(order)
	for _, k in ipairs(order) do
		local text = string.gsub(template, MARK, "section.tn-pane:nth-of-type(" .. k .. ")")
		table.insert(parts, text)
	end
	return table.concat(parts), order
end

local function draw(cx, why)
	local known = places(cx)
	for pane in pairs(state.lit) do
		if not known[pane] then state.lit[pane] = nil end
	end
	local css, order = sheet_for(known)
	local ok, err = pcall(tern.css, SHEET, css)
	if not ok then note({ cmd = "draw", why = why, verdict = "sheet failed", err = tostring(err) }) end
	return order
end

-- Read every frame line again: per pane the newest wins.
local function read_frames(cx)
	local known = places(cx)
	local lines = complete_lines()
	local want, dropped = {}, 0
	for _, line in ipairs(lines) do
		local pane, value, why = frame_of(line, known)
		if pane then
			want[pane] = value
		elseif why ~= "not a frame line" then
			dropped = dropped + 1
		end
	end
	local lit = {}
	for pane, value in pairs(want) do
		if value == "on" then lit[pane] = true end
	end
	state.lit = lit
	return lines, known, dropped
end

local function run_frame(cx)
	local lines, known, dropped = read_frames(cx)
	local newest = lines[#lines]
	local verdict, why = "no line", nil
	if newest then
		local pane, value, reason = frame_of(newest, known)
		if pane then
			verdict = "frame " .. value
			why = pane
		else
			verdict, why = "dropped", reason
		end
	end
	local order = draw(cx, "frame")
	local lit_places = tern.json.array()
	for _, k in ipairs(order) do table.insert(lit_places, k) end
	note({ cmd = "frame", verdict = verdict, why = why, lit = lit_places, dropped = dropped })
end

-- The first pane of this window that holds a block of `kind`, or nil.
local function pane_of_kind(cx, kind)
	local ok, list = pcall(function() return cx.session:panes() end)
	if not ok or type(list) ~= "table" then return nil end
	for _, p in ipairs(list) do
		if type(p) == "table" and p.block == kind then return p.pane end
	end
	return nil
end

local function run_tick(cx)
	local lines = complete_lines()
	local newest = lines[#lines]
	if not newest then
		note({ cmd = "tick", verdict = "dropped", why = "no line" })
		return
	end
	local obj = decode(newest)
	if not obj then
		note({ cmd = "tick", verdict = "dropped", why = "not one JSON object" })
		return
	end
	if type(obj.kind) ~= "string" or not CALL_KINDS[obj.kind] then
		note({ cmd = "tick", verdict = "dropped", why = "not a call line" })
		return
	end
	local pane, why = pane_of(obj.pane, places(cx))
	if not pane then
		note({ cmd = "tick", verdict = "dropped", why = why })
		return
	end
	local count, cwhy = count_of(obj.count)
	if not count then
		note({ cmd = "tick", verdict = "dropped", why = cwhy })
		return
	end
	local to = "nobody"
	if state.rings and type(state.rings.tick) == "function" then
		local ok = pcall(state.rings.tick, cx, pane, count)
		to = ok and "rings.tick" or "rings.tick failed"
	else
		local rp = pane_of_kind(cx, RINGS_KIND)
		if rp then
			local ok = pcall(cx.session.event, cx.session, rp,
				{ ev = "action", id = "main", act = "tick", pane = pane, count = count })
			to = ok and "rings block" or "rings block failed"
		end
	end
	note({ cmd = "tick", verdict = "tick", pane = pane, count = count, to = to })
end

-- Whether a pane's block has ended: Tern keeps the pane, with its own card over it ("Shell exited
-- with code 1"), when the block's program stops, for one when its plugin was removed. In a
-- window, Tern's pane listing gives a plugin block no exit status (`exited` is for terminal and
-- agent panes; read on Tern 0.9.40), but an ended block has no surface left to read, while a
-- live one always has its view's tree. An exit status or a startup error, where Tern gives one,
-- counts too.
local function ended(cx, p)
	if p.exited ~= nil or (type(p.error) == "string" and p.error ~= "") then return true end
	local ok, tree = pcall(function()
		return cx.session:surface(p.pane, { as = "text", depth = 0, nodes = 1, max_chars = 64 })
	end)
	return ok and tree == nil
end

-- The first live pane of this window that holds a block of `kind` (nil when none), and every
-- pane of that kind whose block has ended, each { pane, exited, error }.
local function live_and_ended(cx, kind)
	local live, gone = nil, {}
	local ok, list = pcall(function() return cx.session:panes() end)
	if ok and type(list) == "table" then
		for _, p in ipairs(list) do
			if type(p) == "table" and p.block == kind then
				if ended(cx, p) then
					table.insert(gone, { pane = p.pane, exited = p.exited, error = p.error })
				elseif not live then
					live = p.pane
				end
			end
		end
	end
	return live, gone
end

-- "Open setup": an open setup tab comes to the front (cx.layout:focus shows its tab); with none,
-- a new tab holds one. A setup tab Tern brought back after a restart counts as open. A setup pane
-- whose block has ended counts as none: a new setup tab opens, and the ended pane closes.
local function run_open_setup(cx)
	local pane, gone = live_and_ended(cx, SETUP_KIND)
	local dead = tern.json.array()
	for _, g in ipairs(gone) do table.insert(dead, g) end
	if pane then
		local okf, errf = pcall(function() cx.layout:focus(pane) end)
		note({ cmd = "open-setup", verdict = okf and "front" or "front failed", pane = pane,
			ended = dead, err = (not okf) and tostring(errf) or nil })
		return
	end
	local ok, made = pcall(cx.new_block, cx, SETUP_KIND, {}, "tab")
	if ok and made then
		for _, g in ipairs(gone) do pcall(function() cx.layout:close(g.pane) end) end
	end
	note({ cmd = "open-setup", verdict = ok and "opened" or "failed", pane = ok and made or nil,
		ended = dead, err = (not ok) and tostring(made) or nil })
end

local function hidden(_cx) return false end

function M.window(ctx)
	state.data = (ctx and ctx.data) or tern.plugin.data
	state.rings = ctx and ctx.rings or nil
	local ok, text = pcall(tern.fs.read, tern.plugin.dir .. "/frame.css")
	state.template = (ok and type(text) == "string") and text or ""
	tern.command({ id = "open-setup", title = "Open setup", icon = "sliders", run = function(cx)
		local okr, err = pcall(run_open_setup, cx)
		if not okr then note({ cmd = "open-setup", verdict = "failed", err = tostring(err) }) end
	end })
	tern.command({ id = "frame", title = "Light the frame", available = hidden, run = function(cx)
		local okr, err = pcall(run_frame, cx)
		if not okr then note({ cmd = "frame", verdict = "failed", err = tostring(err) }) end
	end })
	tern.command({ id = "tick", title = "Tick a ring", available = hidden, run = function(cx)
		local okr, err = pcall(run_tick, cx)
		if not okr then note({ cmd = "tick", verdict = "failed", err = tostring(err) }) end
	end })
	local function again(why)
		return function(_ev, cx)
			if cx then pcall(draw, cx, why) end
		end
	end
	for _, name in ipairs({ "pane_created", "pane_closed", "tab_created", "tab_closed" }) do
		tern.on(name, again(name))
	end
	tern.on("window_start", function(cx)
		pcall(function()
			read_frames(cx)
			draw(cx, "window_start")
		end)
	end)
	note({ cmd = "load", verdict = "ready", template = #state.template })
end

return M
