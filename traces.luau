-- AI Event Rings: the traces, the motion of the rings tab.
-- A module of plain functions with no Tern call and no state. Each returns the SVG text of one
-- trace, already age_ms into its flight, for the rings block's fly layer (rings.luau):
--   traces.streak(from_xy, to_xy, seed, age_ms)       a call starts: 7 white dashes, 450 ms
--   traces.beam(at_xy, angle, seed, age_ms, failed)   a call ends: 3 lines of 5 dashes, 520 ms
--   traces.sparks(at_xy, angle, seed, age_ms)         a call fails: 7 red arcs, 40 ms apart
--   traces.ribbon(from_xy, to_xy, age_ms, failed)     120 ms after the end, 8 dashes, 720 ms
--   traces.pulse(tick)                                a call runs: its tick, beating white
--   traces.alive(kind, age_ms)                        whether a trace of that kind still flies
--   traces.CLASSES                                    every class name traces.css keys on
--   traces.sheet()                                    the text of traces.css (see below)
-- A point is { x, y } in the fly layer's px; an angle is radians from 3 o'clock, clockwise, as
-- the rings draw. seed is the call's id, so the same call draws the same curve at every redraw.
-- age_ms is the time since the call's start (streak) or its end (beam, sparks, ribbon), so the
-- ribbon's 120 ms wait is its own. A tick is { cx, cy, r, s0, s1, lw }: the ring's middle and
-- radius, the tick's stretch along the ring (lengths from 3 o'clock, as rings.luau's dash_circle
-- takes them) and its width.
--
-- How a trace moves: Tern's SVG takes only the translate part of an animated CSS transform, so:
--   * a trace is a quadratic Bezier P(t) = P0 + t A + t^2 B, A = 2 (P1 - P0), B = P0 - 2 P1 + P2,
--     and an outer g's transform ATTRIBUTE maps the unit curve (t, t^2) onto it;
--   * each dash is a chain of round dots: each dot is a g that traces.css moves along the unit
--     curve by translate alone, holding a g with the outer matrix's inverse, so the dot is drawn
--     round, in the fly layer's own px;
--   * a beam is straight: its unit y is the unit normal, and its keyframes keep y at 0.
-- The easing (in-out quad; linear for the beam) and each dot's place in its dash are baked into
-- STOPS keyframe stops. traces.sheet() writes traces.css from these same numbers, so the sheet
-- and the drawing cannot drift apart: a changed number means writing traces.css again with it.
-- A redraw while a trace flies carries it on: each timing's delay is the trace's own delay less
-- age_ms (a negative delay), carried by timing classes (Tern reads no timing from an inline style
-- on SVG) and, beside them, the same as an inline style.
-- Traces are white and red only: red is a failed call.

local M = {}

local f = string.format
local floor, max, min, sqrt, abs = math.floor, math.max, math.min, math.sqrt, math.abs
local sin, cos, pi = math.sin, math.cos, math.pi

local WHITE, RED = "#ffffff", "#ff485c"

-- Each kind of trace: n dashes over the last `tail` of the curve, each 0.72 of its share,
-- brighter and wider toward the head; the ease; round dots per dash, the dots' glow (px wider,
-- share of the dash's opacity) and the arcs' cap on a dot's size.
local KIND = {
	st = { n = 7, tail = 0.38, ease = "quad", dots = 5, glow = { 2.2, 0.18 } },
	rb = { n = 8, tail = 0.30, ease = "quad", dots = 9, glow = { 2.2, 0.18 } },
	sp = { n = 5, tail = 0.75, ease = "quad", dots = 9, glow = { 1.0, 0.12 }, cap = 0.5 },
	-- a beam's three lines lie 3.5 px apart: any glow would merge them into one bar
	bm = { n = 5, tail = 0.45, ease = "linear", dots = 3, glow = { 0, 0 } },
}
local ORDER = { "st", "rb", "sp", "bm" }
local STOPS = 25 -- keyframe stops per dot, linear between them
local TOUCH = 0.6 -- a dot's radius is at least this share of the gap to the next dot in its dash

-- The motions' numbers: each trace's time, width and reach
local STREAK_MS, STREAK_W = 450, 3.2
local BEAM_MS, BEAM_GAP, BEAM_REACH, BEAM_SPAN = 520, 3.5, 70, 90
local RIBBON_MS, RIBBON_AFTER, RIBBON_RISE, RIBBON_W = 720, 120, 70, 3.0
local SPARKS, SPARK_GAP, SPARK_MIN, SPARK_SPAN, SPARK_W = 7, 40, 450, 350, 1.8
-- a tick that runs: alpha 0.6 + 0.4 sin(now / 130), so one beat every 2 pi 130 ms, drawn 1.25
-- times a tick's width with a white glow
local PULSE_MS, PULSE_WIDTH, PULSE_GLOW, PULSE_STOPS = 817, 1.25, 6, 12

-- The close glide: when a session closes, each newer ring moves out one place, sliding there as
-- r += (target - r) min(1, dt 5). Tern 0.9.40 moves no circle's r or cx from a keyframe,
-- class-timed or SMIL, but does take an animated scale on a group and a translate. So rings.luau
-- draws a moved ring at its new radius in a group scaled about the rings' middle from old / new
-- up to 1, and its number plate moved back by the ring gap, then home. The ease runs over
-- GLIDE_MS, ended exactly (its 8 % left at 0.5 s spread across the glide). Each keyframe is baked
-- from the rings' band for twelve rings or fewer (rings.luau's geometry(): the desk's 412 to 96
-- units, the phone's 193.6 to 0.26 of it, twelve slots); a pair of radii with no keyframe glides
-- none (past twelve rings every ring shifts). Its classes stay drawn GLIDE_HOLD more, so a redraw
-- that Tern paints late (up to about half a second) cuts no tail.
local GLIDE_MS, GLIDE_HOLD, GLIDE_RATE, GLIDE_STOPS, GLIDE_SLOTS = 500, 500, 5, 11, 12
local GLIDE_BANDS = { { 412, 96 }, { 193.6, 193.6 * 0.26 } }

local LIFE = {
	streak = STREAK_MS,
	beam = BEAM_MS,
	ribbon = RIBBON_AFTER + RIBBON_MS,
	sparks = (SPARKS - 1) * SPARK_GAP + SPARK_MIN + SPARK_SPAN,
	glide = GLIDE_MS + GLIDE_HOLD,
}

local function dot_class(kind, dash, dot)
	return f("tc-%s-%d-%d", kind, dash, dot)
end

-- Tern's SVG takes no animation timing from an inline style: a trace timed by its style alone
-- never moves. So every timing also rides on two classes, to the nearest 10 ms: tc-u<k>, a
-- duration of k x 10 ms;
-- tc-n<k> and tc-p<k>, a delay of -k x 10 and +k x 10 ms. Their ranges cover every flight: the
-- shortest and longest durations, a delay back to the longest life, forward to the latest start.
local U_MIN = floor(min(STREAK_MS, BEAM_MS, RIBBON_MS, SPARK_MIN, GLIDE_MS) / 10)
local U_MAX = -floor(-max(STREAK_MS, BEAM_MS, RIBBON_MS, SPARK_MIN + SPARK_SPAN, GLIDE_MS) / 10)
local N_MAX = -floor(-max(LIFE.streak, LIFE.beam, LIFE.ribbon, LIFE.sparks, LIFE.glide) / 10)
local P_MAX = -floor(-max(RIBBON_AFTER, (SPARKS - 1) * SPARK_GAP) / 10)

local function timing_classes(dur, delay)
	local u = max(U_MIN, min(U_MAX, floor(dur / 10 + 0.5)))
	local k = floor(delay / 10 + 0.5)
	if k > 0 then return f("tc-u%d tc-p%d", u, min(k, P_MAX)) end
	return f("tc-u%d tc-n%d", u, min(-k, N_MAX))
end

-- The class names traces.css keys on: the light of a trace (tc-o; tc-of, a beam's, fades as it
-- flies), the dots' shared timing (tc-d), the pulse (tc-pu), the timing classes and each dot's
-- own keyframes.
local CLASSES = { "tc-o", "tc-of", "tc-d", "tc-pu" }
for u = U_MIN, U_MAX do table.insert(CLASSES, f("tc-u%d", u)) end
for k = 0, N_MAX do table.insert(CLASSES, f("tc-n%d", k)) end
for k = 1, P_MAX do table.insert(CLASSES, f("tc-p%d", k)) end
for _, kind in ipairs(ORDER) do
	for dash = 1, KIND[kind].n do
		for dot = 1, KIND[kind].dots do
			table.insert(CLASSES, dot_class(kind, dash, dot))
		end
	end
end
-- the glide's: its shared timing (tc-g), each band's plate (tc-gp<b>) and each ring's move from
-- slot k + 1 to slot k (tc-gr<b>-<k>)
table.insert(CLASSES, "tc-g")
for b = 1, #GLIDE_BANDS do
	table.insert(CLASSES, f("tc-gp%d", b))
	for k = 1, GLIDE_SLOTS - 1 do table.insert(CLASSES, f("tc-gr%d-%d", b, k)) end
end
M.CLASSES = CLASSES

-- Seeded draws (linear congruential steps), seeded by a call's id
local function draws(seed)
	local s, text = 0, seed
	for i = 1, #text do
		s = (s * 31 + string.byte(text, i)) % 4294967296
	end
	return function()
		s = (s * 1664525 + 1013904223) % 4294967296
		return s / 4294967296
	end
end

-- A trace's timing: its classes (the timing Tern reads) and the same numbers as an inline style
local function timing(dur, delay, age_ms)
	return timing_classes(dur, delay - age_ms),
		f(' style="animation-duration:%dms;animation-delay:%dms"', floor(dur + 0.5),
			floor(delay - age_ms + 0.5))
end

-- One trace: the curve p = { x0, y0, x1, y1, x2, y2 } (P0, the control P1, P2).
local function trace(kind, p, w, col, dur, delay, age_ms)
	local K = KIND[kind]
	local x0, y0, cx, cy, x2, y2 = p[1], p[2], p[3], p[4], p[5], p[6]
	local ax, ay = 2 * (cx - x0), 2 * (cy - y0)
	local la = sqrt(ax * ax + ay * ay)
	local bx, by
	if kind == "bm" then
		if la < 1e-6 then return "" end
		bx, by = -ay / la, ax / la
	else
		bx, by = x0 - 2 * cx + x2, y0 - 2 * cy + y2
		if abs(ax * by - ay * bx) < 1e-3 * (la * la + 1) then
			-- a straight curve leaves the matrix flat: the control point moves half a px off the
			-- chord, which keeps P(1) = P0 + A + B on the end it was given
			local chx, chy = x2 - x0, y2 - y0
			local cl = sqrt(chx * chx + chy * chy)
			if cl < 1e-6 then chx, chy, cl = 1, 0, 1 end
			ax, ay = ax - chy / cl, ay + chx / cl
			bx, by = bx + chy / cl, by - chx / cl
			la = sqrt(ax * ax + ay * ay)
		end
	end
	local det = ax * by - ay * bx
	if abs(det) < 1e-9 then return "" end
	local inv = f("matrix(%.6f %.6f %.6f %.6f 0 0)", by / det, -ay / det, -bx / det, ax / det)
	-- the gap between a dash's dots, in px, where the trace runs fastest along its curve
	local speed = la
	if kind ~= "bm" then speed = max(la, sqrt((ax + 2 * bx) ^ 2 + (ay + 2 * by) ^ 2)) end
	local gap = 0.72 * K.tail / K.n / (K.dots - 1) * speed
	local tc, tm = timing(dur, delay, age_ms)
	local out = {}
	table.insert(out, f('<g class="%s %s"%s>', kind == "bm" and "tc-of" or "tc-o", tc, tm))
	table.insert(out, f('<g transform="matrix(%.4f %.4f %.4f %.4f %.2f %.2f)">', ax, ay, bx, by, x0, y0))
	for dash = 1, K.n do
		local k = dash / K.n
		local op = 0.2 + 0.8 * k
		local rw = w * (0.45 + 0.55 * k) / 2
		local mark, halo = nil, ""
		if kind == "bm" then
			-- each dot a short stroke along the beam, as long as the gap: one line per dash
			local ux, uy = ax / la * gap * 0.525, ay / la * gap * 0.525
			mark = f('<path d="M%.2f %.2fL%.2f %.2f" stroke="%s" stroke-opacity="%.2f" stroke-width="%.2f" stroke-linecap="round"/>',
				-ux, -uy, ux, uy, col, op, 2 * max(0.35, rw))
		else
			local r = max(0.6, rw, TOUCH * gap)
			if K.cap then r = max(min(r, rw + K.cap), 0.6) end
			mark = f('<circle r="%.2f" fill="%s" fill-opacity="%.2f"/>', r, col, op)
			halo = f('<circle r="%.2f" fill="%s" fill-opacity="%.2f"/>', r + K.glow[1], col, K.glow[2] * op)
		end
		for dot = 1, K.dots do
			table.insert(out, f('<g class="tc-d %s %s"%s><g transform="%s">%s%s</g></g>',
				dot_class(kind, dash, dot), tc, tm, inv, halo, mark))
		end
	end
	table.insert(out, "</g></g>")
	return table.concat(out)
end

function M.streak(from_xy, to_xy, seed, age_ms)
	-- each streak starts at a random point within 0.3 of the way out to the tick, around from_xy,
	-- the dark middle
	local r = draws("streak " .. tostring(seed))
	local x1, y1 = to_xy[1], to_xy[2]
	local reach = sqrt((x1 - from_xy[1]) ^ 2 + (y1 - from_xy[2]) ^ 2)
	local a, d = r() * 2 * pi, r() * 0.3 * reach
	local x0, y0 = from_xy[1] + cos(a) * d, from_xy[2] + sin(a) * d
	local bend = (r() - 0.5) * 0.7
	local dx, dy = x1 - x0, y1 - y0
	return trace("st", { x0, y0, (x0 + x1) / 2 - dy * bend, (y0 + y1) / 2 + dx * bend, x1, y1 },
		STREAK_W, WHITE, STREAK_MS, 0, age_ms)
end

function M.beam(at_xy, angle, seed, age_ms, failed)
	local reach = BEAM_REACH + draws("beam " .. tostring(seed))() * BEAM_SPAN
	local ca, sa = cos(angle), sin(angle)
	local col = failed and RED or WHITE
	local out = { "<g>" }
	for j = -1, 1 do
		local x, y = at_xy[1] - sa * j * BEAM_GAP, at_xy[2] + ca * j * BEAM_GAP
		local x2, y2 = x + ca * reach, y + sa * reach
		table.insert(out, trace("bm", { x, y, (x + x2) / 2, (y + y2) / 2, x2, y2 },
			j == 0 and 2.6 or 1.3, col, BEAM_MS, 0, age_ms))
	end
	table.insert(out, "</g>")
	return table.concat(out)
end

function M.sparks(at_xy, angle, seed, age_ms)
	-- seven arcs back across the tick, each on seven draws in its order
	local r = draws("sparks " .. tostring(seed))
	local x0, y0 = at_xy[1], at_xy[2]
	local ca, sa = cos(angle), sin(angle)
	local out = { "<g>" }
	for i = 0, SPARKS - 1 do
		local ex = x0 - ca * (20 + r() * 60) + (r() - 0.5) * 90
		local ey = y0 - sa * (20 + r() * 60) + (r() - 0.5) * 90
		local mx = (x0 + ex) / 2 + (r() - 0.5) * 70
		local my = (y0 + ey) / 2 + (r() - 0.5) * 70
		local dur = SPARK_MIN + r() * SPARK_SPAN
		table.insert(out, trace("sp", { x0, y0, mx, my, ex, ey }, SPARK_W, RED, dur, i * SPARK_GAP, age_ms))
	end
	table.insert(out, "</g>")
	return table.concat(out)
end

function M.ribbon(from_xy, to_xy, age_ms, failed)
	local x0, y0, x1, y1 = from_xy[1], from_xy[2], to_xy[1], to_xy[2]
	return trace("rb", { x0, y0, (x0 + x1) / 2, min(y0, y1) - RIBBON_RISE, x1, y1 }, RIBBON_W,
		failed and RED or WHITE, RIBBON_MS, RIBBON_AFTER, age_ms)
end

-- A stretch {s0, s1} of a ring of length C as a circle's stroke-dasharray (rings.luau's way)
local function dasharray(C, s0, s1)
	local a, len = s0 % C, s1 - s0
	if a + len <= C then
		return f("0 %.2f %.2f %.2f", a, len, max(0, C - a - len))
	end
	local e = a + len - C
	return f("%.2f %.2f %.2f", e, a - e, C - a)
end

function M.pulse(tick)
	local C = 2 * pi * tick.r
	local w = PULSE_WIDTH * tick.lw
	local function ring(s0, s1, op, width)
		return f('<circle cx="%.2f" cy="%.2f" r="%.2f" fill="none" stroke="%s" stroke-opacity="%s" stroke-width="%.2f" stroke-dasharray="%s"/>',
			tick.cx, tick.cy, tick.r, WHITE, op, width, dasharray(C, s0, s1))
	end
	local g = PULSE_GLOW / 2
	return f('<g class="tc-pu">%s%s</g>', ring(tick.s0 - g, tick.s1 + g, "0.2", w + PULSE_GLOW),
		ring(tick.s0, tick.s1, "1", w))
end

-- A slot's radius in band b, for twelve rings or fewer (rings.luau's geometry())
local function band_r(b, slot)
	local hi, lo = GLIDE_BANDS[b][1], GLIDE_BANDS[b][2]
	return hi - (slot - 1) * (hi - lo) / (GLIDE_SLOTS - 1)
end

-- The share of the glide done at time share q: 1 - e^(-5 t), ended exactly
local function glide_ease(q)
	local E, k = 2.718281828459045, GLIDE_RATE * GLIDE_MS / 1000
	return (1 - E ^ (-k * q)) / (1 - E ^ (-k))
end

-- A ring that moves out one place, from radius r_from to r_to (units of its drawing), age_ms into
-- its glide: the class words of the ring's scaled group and of its plate's group; nil when no
-- keyframe holds that pair of radii, or once its life is over.
function M.glide(r_from, r_to, age_ms)
	if age_ms >= LIFE.glide then return nil end
	for b = 1, #GLIDE_BANDS do
		for k = 1, GLIDE_SLOTS - 1 do
			if abs(band_r(b, k) - r_to) < 0.01 and abs(band_r(b, k + 1) - r_from) < 0.01 then
				local tc = timing_classes(GLIDE_MS, -age_ms)
				return f("tc-g tc-gr%d-%d %s", b, k, tc), f("tc-g tc-gp%d %s", b, tc)
			end
		end
	end
	return nil
end

function M.alive(kind, age_ms)
	local life = LIFE[kind]
	if not life then error("traces.alive: no trace kind " .. tostring(kind)) end
	return age_ms < life
end

-- ---------------------------------------------------------------- the sheet

local function ease(kind, t)
	if KIND[kind].ease == "linear" then return t end
	if t < 0.5 then return 2 * t * t end
	return 1 - (2 - 2 * t) ^ 2 / 2
end

-- A number as short as CSS takes it: no trailing zeros, no leading zero
local function num(v, places)
	local s = f("%." .. places .. "f", v)
	local e = #s
	while string.sub(s, e, e) == "0" do e = e - 1 end
	if string.sub(s, e, e) == "." then e = e - 1 end
	s = string.sub(s, 1, e)
	if string.sub(s, 1, 2) == "0." then
		s = string.sub(s, 2)
	elseif string.sub(s, 1, 3) == "-0." then
		s = "-" .. string.sub(s, 3)
	end
	if s == "" or s == "-0" or s == "-" then return "0" end
	return s
end

-- Dot `dot` of dash `dash` of a trace of `kind` at time share q: its place on the unit curve
local function place(kind, dash, dot, q)
	local K = KIND[kind]
	local e = ease(kind, q)
	local u0 = max(0, e - K.tail)
	local u = u0 + (dash - 1 + 0.72 * (dot - 1) / (K.dots - 1)) * (e - u0) / K.n
	return u, u * u
end

function M.sheet()
	local out = {
		"@keyframes tc-o{0%{opacity:0}.01%{opacity:1}99.99%{opacity:1}100%{opacity:0}}",
		"@keyframes tc-of{0%{opacity:0}.01%{opacity:1}100%{opacity:0}}",
	}
	local beat = {}
	for s = 0, PULSE_STOPS do
		local q = s / PULSE_STOPS
		table.insert(beat, f("%s%%{opacity:%s}", num(q * 100, 2), num(0.6 + 0.4 * sin(2 * pi * q), 3)))
	end
	table.insert(out, "@keyframes tc-pu{" .. table.concat(beat) .. "}")
	table.insert(out, ".tc-o,.tc-of,.tc-d{animation-timing-function:linear;animation-fill-mode:both}")
	table.insert(out, ".tc-o{animation-name:tc-o}")
	table.insert(out, ".tc-of{animation-name:tc-of}")
	table.insert(out, f(".tc-pu{animation-name:tc-pu;animation-duration:%dms;animation-timing-function:linear;animation-iteration-count:infinite}",
		PULSE_MS))
	for u = U_MIN, U_MAX do table.insert(out, f(".tc-u%d{animation-duration:%dms}", u, u * 10)) end
	for k = 0, N_MAX do table.insert(out, f(".tc-n%d{animation-delay:%dms}", k, -k * 10)) end
	for k = 1, P_MAX do table.insert(out, f(".tc-p%d{animation-delay:%dms}", k, k * 10)) end
	for _, kind in ipairs(ORDER) do
		for dash = 1, KIND[kind].n do
			for dot = 1, KIND[kind].dots do
				local name = dot_class(kind, dash, dot)
				local stops = {}
				for s = 0, STOPS - 1 do
					local q = s / (STOPS - 1)
					local x, y = place(kind, dash, dot, q)
					local at = kind == "bm" and f("translate(%spx)", num(x, 4))
						or f("translate(%spx,%spx)", num(x, 4), num(y, 4))
					table.insert(stops, f("%s%%{transform:%s}", num(q * 100, 2), at))
				end
				table.insert(out, f("@keyframes %s{%s}", name, table.concat(stops)))
				table.insert(out, f(".%s{animation-name:%s}", name, name))
			end
		end
	end
	-- the close glide: per band, the plate's move home and each slot's scale up to its radius
	table.insert(out, ".tc-g{animation-timing-function:linear;animation-fill-mode:both}")
	for b = 1, #GLIDE_BANDS do
		local gap = band_r(b, 1) - band_r(b, 2)
		local stops = {}
		for s = 0, GLIDE_STOPS - 1 do
			local q = s / (GLIDE_STOPS - 1)
			table.insert(stops, f("%s%%{transform:translate(%spx)}", num(q * 100, 2),
				num(gap * (1 - glide_ease(q)), 3)))
		end
		table.insert(out, f("@keyframes tc-gp%d{%s}", b, table.concat(stops)))
		table.insert(out, f(".tc-gp%d{animation-name:tc-gp%d}", b, b))
		for k = 1, GLIDE_SLOTS - 1 do
			local s0 = band_r(b, k + 1) / band_r(b, k)
			stops = {}
			for s = 0, GLIDE_STOPS - 1 do
				local q = s / (GLIDE_STOPS - 1)
				table.insert(stops, f("%s%%{transform:scale(%s)}", num(q * 100, 2),
					num(s0 + (1 - s0) * glide_ease(q), 5)))
			end
			table.insert(out, f("@keyframes tc-gr%d-%d{%s}", b, k, table.concat(stops)))
			table.insert(out, f(".tc-gr%d-%d{animation-name:tc-gr%d-%d}", b, k, b, k))
		end
	end
	return table.concat(out, "\n") .. "\n"
end

return M
