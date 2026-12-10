-- version.luau: the daily version check.
--
-- Host half (M.host): at most once a day, it reads this plugin's own plugin.toml on the default
-- branch of its public repository, through GitHub's raw file address (ORIGIN .. PATH), and keeps
-- what it found in Tern's store for the plugin. That one read is the only request the plugin
-- makes: nothing about the person is sent, only the plugin's name as the User-Agent and the ETag
-- of the last answer.
-- Window half (M.window): when the store names a version newer than the installed one, it shows
-- one notice inside Tern with the update line, once per newer version, and keeps that version as
-- told, so the same version is never told twice. The plugin never installs a version.
--
-- The store (tern.kv). Written here:
--   last_try      { at = <seconds>, wait = <seconds> }: when the last request went out, and how
--                 long to wait after it before the next (a day, or longer when a refusal's
--                 retry-after asks for longer)
--   last_answer   { at = <seconds>, version = "<x.y.z>" }: the last answer (200 with a version, or
--                 304) and the version it named
--   etag          the ETag of that answer, sent back so an unchanged file answers 304
--   seen_version  the newest version a notice told of (the window half)
-- Read here, written by the setup page on a person's click:
--   check         false turns the check off; any other value leaves it on
--   check_listed  true once the setup page has shown the check's line and its switch; until then
--                 no request is made
--
-- Answers. Only 200 (a file to read) and 304 (unchanged) are answers. Any other status is a
-- refusal: Tern hands it over as a status with no error, so the check reads retry-after, stays
-- silent, and waits a day or what retry-after asks, whichever is longer. A network failure comes
-- as an error string, written to the log and never shown. A 200 whose text holds no version line
-- is a broken answer: nothing is kept from it. None of these shows anything; the next try is the
-- next day.
--
-- The clock. A try is due a day after the last one. A clock set back before the last try counts
-- the last try as made now, so no request goes out, and the next is due a day later.
--
-- A test's road, armed only while the marker file version-test-mode sits in the data folder at
-- load (only a test writes it): the check's own timer does not run; each new { n, origin, now } in
-- version-test-in.json runs one try at the clock `now` (seconds), against `origin` in place of
-- GitHub's, which must be http://127.0.0.1:<port>, and writes what happened to
-- version-test-out.json: { n, asked, why?, url?, status?, result?, version?, wait?, error? }.
local tern = tern or require("tern")

local M = {}

local ORIGIN = "https://raw.githubusercontent.com"
local PATH = "/shammy-1984/ai-event-rings/HEAD/plugin.toml"
local DAY = 86400
local FIRST_MS = 60 * 1000 -- the first look after load
local TICK_MS = 30 * 60 * 1000 -- then a look this often; a request goes out only when one is due
local FETCH_MS = 15000
local NOTICE_MS = 2000 -- how often a window looks for a version to tell of
local MAX_BODY = 65536

M.UPDATE_LINE = "tern plugin install github.com/shammy-1984/ai-event-rings --force"

local function kv(key)
	local ok, value = pcall(tern.kv.get, key)
	if ok then return value end
	return nil
end

local function keep(key, value)
	pcall(tern.kv.set, key, value)
end

local function read_json(path)
	local ok, raw = pcall(tern.fs.read, path, 65536)
	if not ok or type(raw) ~= "string" then return nil end
	local okd, value = pcall(tern.json.decode, raw)
	if okd and type(value) == "table" then return value end
	return nil
end

local function logger(path)
	local lines = {}
	return function(text)
		table.insert(lines, os.date("!%Y-%m-%dT%H:%M:%SZ") .. " " .. text)
		if #lines > 200 then table.remove(lines, 1) end
		pcall(tern.fs.write, path, table.concat(lines, "\n") .. "\n")
	end
end

-- "1.2.3" -> { 1, 2, 3 }; nil unless it is three numbers
local function numbers(text)
	if type(text) ~= "string" then return nil end
	local a, b, c = string.match(text, "^(%d+)%.(%d+)%.(%d+)$")
	if not a then return nil end
	return { tonumber(a), tonumber(b), tonumber(c) }
end

-- True when version text `a` is newer than version text `b`; false when either is not a version.
function M.newer(a, b)
	local x, y = numbers(a), numbers(b)
	if not x or not y then return false end
	for i = 1, 3 do
		if x[i] ~= y[i] then return x[i] > y[i] end
	end
	return false
end

-- The `version` line of a plugin.toml's text, read before its first table; nil when it has none.
function M.version_in(text)
	if type(text) ~= "string" or #text > MAX_BODY then return nil end
	for line in string.gmatch(text, "[^\r\n]+") do
		if string.match(line, "^%s*%[") then break end
		local v = string.match(line, '^%s*version%s*=%s*"([^"]*)"%s*$')
		if v then return numbers(v) and v or nil end
	end
	return nil
end

-- The installed plugin's version, from its own plugin.toml.
function M.installed()
	local ok, text = pcall(tern.fs.read, tern.plugin.dir .. "/plugin.toml", MAX_BODY)
	return ok and M.version_in(text) or nil
end

-- What the setup page shows: { on, at (the last answer's time, seconds, or nil), newer (a
-- version newer than the installed one, or nil) }.
function M.news()
	local answer = kv("last_answer")
	answer = type(answer) == "table" and answer or {}
	local v = answer.version
	return { on = kv("check") ~= false, at = tonumber(answer.at),
		newer = M.newer(v, M.installed()) and v or nil }
end

function M.host(ctx)
	local data = (ctx and ctx.data) or tern.plugin.data
	local log = logger(data .. "/version-log.txt")
	local installed = M.installed()
	local agent = "ai-event-rings/" .. tostring(installed or "unknown")
	local busy = false

	-- What one answer means; it keeps what the answer gave and returns the out record's fields.
	local function judge(r, now, answer, out)
		if type(r) ~= "table" then
			out.result = "failed"
			out.error = "no result"
			return
		end
		out.status = r.status
		local headers = type(r.headers) == "table" and r.headers or {}
		if r.error then
			out.result = "failed"
			out.error = tostring(r.error)
			log("no answer: " .. out.error)
		elseif r.status == 200 then
			local v = M.version_in(r.body)
			if not v then
				out.result = "broken"
				log("a broken answer: status 200 with no version line, " .. #tostring(r.body or "") .. " bytes")
				return
			end
			keep("last_answer", { at = now, version = v })
			keep("etag", type(headers.etag) == "string" and headers.etag or nil)
			out.version = v
			out.result = M.newer(v, installed) and "newer" or "same"
			log("answer: version " .. v .. " (" .. out.result .. ")")
		elseif r.status == 304 then
			if type(answer) == "table" and numbers(answer.version) then
				keep("last_answer", { at = now, version = answer.version })
				out.version = answer.version
				out.result = "unchanged"
				log("answer: unchanged, version " .. answer.version)
			else
				out.result = "broken"
				log("a broken answer: 304 with no version kept")
			end
		else
			out.result = "refused"
			local ra = tonumber(headers["retry-after"])
			if ra and ra > DAY then
				keep("last_try", { at = now, wait = math.floor(ra) })
				out.wait = math.floor(ra)
			end
			log("refused: status " .. tostring(r.status) .. ", retry-after "
				.. tostring(headers["retry-after"]))
		end
	end

	-- One try at the clock `now` (seconds) against `origin`, if one is due; done(out) gets what
	-- happened, after the answer when a request went out.
	local function try(now, origin, done)
		if kv("check") == false then return done({ asked = false, why = "off" }) end
		if kv("check_listed") ~= true then return done({ asked = false, why = "not listed" }) end
		if busy then return done({ asked = false, why = "busy" }) end
		local last = kv("last_try")
		if type(last) == "table" and type(last.at) == "number" then
			if now < last.at then
				keep("last_try", { at = now, wait = DAY })
				log("the clock reads before the last try, so the last try counts as made now")
				return done({ asked = false, why = "clock set back" })
			end
			local wait = math.max(DAY, tonumber(last.wait) or DAY)
			if now - last.at < wait then
				return done({ asked = false, why = "not due", due = last.at + wait })
			end
		end
		-- kept before the request goes out, so no crash or reload can send a second one today
		keep("last_try", { at = now, wait = DAY })
		local answer = kv("last_answer")
		local etag = kv("etag")
		local headers = { ["user-agent"] = agent }
		if type(etag) == "string" and etag ~= "" and type(answer) == "table" then
			headers["if-none-match"] = etag
		end
		local url = origin .. PATH
		busy = true
		local ok, err = pcall(tern.fetch, url, { headers = headers, timeout_ms = FETCH_MS }, function(r)
			busy = false
			local out = { asked = true, url = url }
			local okj, errj = pcall(judge, r, now, answer, out)
			if not okj then
				out.result = "failed"
				out.error = tostring(errj)
				log("judging the answer failed: " .. out.error)
			end
			done(out)
		end)
		if not ok then
			busy = false
			log("the request did not start: " .. tostring(err))
			done({ asked = false, why = "did not start", error = tostring(err) })
		end
	end

	local okm, armed = pcall(tern.fs.exists, data .. "/version-test-mode")
	if okm and armed then
		local seen = nil
		local function look()
			local req = read_json(data .. "/version-test-in.json")
			if req and req.n ~= nil and req.n ~= seen then
				seen = req.n
				local n = req.n
				local function write(out)
					out.n = n
					pcall(tern.fs.write, data .. "/version-test-out.json", tern.json.encode(out, true) .. "\n")
				end
				local origin = type(req.origin) == "string"
					and string.match(req.origin, "^http://127%.0%.0%.1:%d+$") and req.origin or nil
				local now = tonumber(req.now)
				if not origin or not now then
					write({ asked = false, why = "test input refused" })
				else
					local okt, errt = pcall(try, now, origin, write)
					if not okt then write({ asked = false, why = "try failed", error = tostring(errt) }) end
				end
			end
			tern.timer(500, look)
		end
		tern.timer(500, look)
		log("test mode: tries come from version-test-in.json, installed " .. tostring(installed))
		return
	end

	local function tick()
		local ok, err = pcall(try, os.time(), ORIGIN, function(out)
			if out.asked or out.why == "clock set back" then
				log("try: " .. tostring(out.result or out.why))
			end
		end)
		if not ok then log("try failed: " .. tostring(err)) end
		tern.timer(TICK_MS, tick)
	end
	tern.timer(FIRST_MS, tick)
	log("host start: installed " .. tostring(installed))
end

function M.window(ctx)
	local data = (ctx and ctx.data) or tern.plugin.data
	local log = logger(data .. "/version-window-log.txt")
	local installed = M.installed()

	local function look(cx)
		local answer = kv("last_answer")
		local v = type(answer) == "table" and answer.version or nil
		if not M.newer(v, installed) then return end
		local told = kv("seen_version")
		if told == v or M.newer(told, v) then return end
		keep("seen_version", v)
		cx:toast("info", string.format("Version %s is out.", v), "To update, run: " .. M.UPDATE_LINE)
		log("notice shown: version " .. v)
	end

	local function tick(cx)
		if cx then
			local ok, err = pcall(look, cx)
			if not ok then log("notice failed: " .. tostring(err)) end
		end
		tern.timer(NOTICE_MS, tick)
	end
	tern.timer(NOTICE_MS, tick)
	log("window start: installed " .. tostring(installed))
end

return M
