-- AI Event Rings, host half. It runs in Tern's session daemon.
-- It loads the vitals, rings, record, setup and version modules, each under pcall, then runs each one's
-- host(ctx) under pcall: a part that fails is written to the log and the rest of the plugin stands.
-- A sibling file loads as require("./<name>"), the same in both halves.
--
-- The vitals reader runs on the vitals module's own host timer. The rings tab is the rings
-- module's block; it draws the vitals panel with vitals.draw(box) and draws again through
-- vitals.on_change(fn).
--
-- The setup block is the setup module's. This file defines a plain stand-in page only when
-- that module is missing or failed.
local tern = tern or require("tern")

local DATA = tern.plugin.data
local LOG = DATA .. "/host-log.txt"
local lines = {}

local function log(text)
	table.insert(lines, os.date("!%Y-%m-%dT%H:%M:%SZ") .. " " .. text)
	if #lines > 200 then table.remove(lines, 1) end
	pcall(tern.fs.write, LOG, table.concat(lines, "\n") .. "\n")
end

local function load(name)
	local ok, mod = pcall(require, "./" .. name)
	if ok and type(mod) == "table" then return mod end
	log("load " .. name .. " failed: " .. tostring(mod))
	return nil
end

local ORDER = { "vitals", "rings", "record", "setup", "version" }

local modules = {}
for _, name in ipairs(ORDER) do
	modules[name] = load(name)
end

-- `paths` starts nil and becomes { python = <full path> } once the machine check below answers
-- (doctor.py, run by the first of the system's Python names that runs it). Until then every part
-- that needs a Python waits; each reads ctx.paths at its next call.
local ctx = { data = DATA, paths = nil, rings = modules.rings, vitals = modules.vitals,
	record = modules.record }

-- vitals first, so the rings block finds the vitals ready when it registers its redraw; the
-- record before the setup page, which uses it
local ran = {}
for _, name in ipairs(ORDER) do
	local mod = modules[name]
	if mod and type(mod.host) == "function" then
		local ok, err = pcall(mod.host, ctx)
		ran[name] = ok
		if not ok then log(name .. ".host failed: " .. tostring(err)) end
	end
end

-- The machine check. doctor.py prints what is on this machine, for the setup page, as its last
-- line, and writes the same object as doctor.json only while the plugin is set up; this half keeps
-- that answer in memory (keep_answer below); the first of the system's Python names whose run answers gives
-- ctx.paths its Python. Each run is cut at DOCTOR_MS. When no Python runs it, this half writes
-- doctor.json itself: no Python; Claude Code, Codex and the NVIDIA card null (it cannot tell,
-- never "not found"); the font and the status line false; and Tern's version when a Tern
-- program answers. While the marker file
-- doctor-test-mode sits in the data folder, no check runs: doctor.json is taken as a test wrote
-- it, its python_path included.
-- The check runs when the host half loads, and again whenever a page calls
-- ctx.check_machine(): it returns at once, true when it starts a check and false while one is
-- still running; the check keeps its answer again when it ends. ctx.check_running() says
-- whether a check is running now.
-- On a Mac, `xcode-select -p` runs first: without Apple's command line tools, /usr/bin/python3 is
-- Apple's stand-in, which asks to install the tools each time it runs. So with no tools, a Python
-- name found in /usr/bin is left out (and with none left, the report says no Python). A test
-- takes this road on any system by writing doctor-mac-test.json in the data folder:
-- { "xcode_select": [argv], "path": [folders, searched in order], "system_bin": <the folder that
-- stands for /usr/bin> }.
local DOCTOR_MS = 20000
local TERN_MS = 5000
local TOOLS_MS = 5000
local DOCTOR_FILE = DATA .. "/doctor.json"
local TEST_MARK = DATA .. "/doctor-test-mode"
local MAC_TEST = DATA .. "/doctor-mac-test.json"
local OS = tern.runtime and tern.runtime.os or ""
local checking = false -- one check at a time
local checks = 0

local function python_names()
	if OS == "windows" then return { { "py", "-3" }, { "python" }, { "python3" } } end
	return { { "python3" }, { "python" } }
end

local function tern_programs()
	local out = {}
	if OS == "windows" then
		local local_app = tern.getenv("LOCALAPPDATA")
		if local_app then table.insert(out, local_app .. "/Programs/Tern/tern.com") end
		table.insert(out, "tern")
	elseif OS == "macos" then
		out = { "/Applications/Tern.app/Contents/MacOS/tern", "tern" }
	else
		local home = tern.getenv("HOME")
		table.insert(out, "tern")
		if home then table.insert(out, home .. "/.local/bin/tern") end
	end
	return out
end

local function set_python(path)
	ctx.paths = (type(path) == "string" and path ~= "") and { python = path } or nil
end

-- The check's answer kept in memory, as its text (ctx.doctor_text), with a count of answers
-- (ctx.doctor_n): the setup page shows it, and carries it to the window half, with no doctor.json.
local function keep_answer(text)
	if type(text) ~= "string" or text == "" then return end
	ctx.doctor_text = text
	ctx.doctor_n = (ctx.doctor_n or 0) + 1
end

-- The last line of a run's output, and that line read as a JSON object (or nil).
local function last_line_json(text)
	local last = nil
	for line in tostring(text or ""):gmatch("[^\r\n]+") do last = line end
	local ok, v = pcall(tern.json.decode, last or "")
	return ok and type(v) == "table" and v or nil, last
end

-- Runs each argv of `list` in turn until judge(result) gives a value, then done(value, i);
-- done(nil) when none did. A program that cannot start counts as no answer.
local function first_answer(list, cut_ms, judge, done, i)
	i = i or 1
	if i > #list then return done(nil) end
	local began = tern.now()
	local ok, err = pcall(tern.process.run, list[i], { timeout_ms = cut_ms }, function(res)
		local value = judge(res)
		log(string.format("machine check %s: status %s, timed out %s, %d ms, %s", list[i][1],
			tostring(res.status), tostring(res.timed_out), math.floor(tern.now() - began),
			value ~= nil and "answered" or "no answer"))
		if value ~= nil then return done(value, i) end
		first_answer(list, cut_ms, judge, done, i + 1)
	end)
	if not ok then
		log("machine check " .. tostring(list[i][1]) .. " did not start: " .. tostring(err))
		first_answer(list, cut_ms, judge, done, i + 1)
	end
end

local function without_python()
	local runs = {}
	for _, program in ipairs(tern_programs()) do table.insert(runs, { program, "--version" }) end
	first_answer(runs, TERN_MS, function(res)
		if res.status ~= 0 or res.timed_out then return nil end
		return tostring(res.stdout or ""):match("%d+%.%d+%.%d+")
	end, function(version)
		local null = tern.json.null
		local report = { python = null, python_path = null, claude = null, codex = null,
			nvidia = null, font = false, status_line = false, tern = version or null }
		local text = tern.json.encode(report, true) .. "\n"
		keep_answer(text)
		local okw, errw = pcall(tern.fs.write, DOCTOR_FILE, text)
		set_python(nil)
		checking = false
		log("machine check: no Python ran it; doctor.json written here: " .. tostring(okw)
			.. (okw and "" or (" " .. tostring(errw))))
	end)
end

-- Runs doctor.py with each Python of `names` in turn; the first that answers gives ctx.paths its
-- Python, and with none this half writes the no-Python report.
local function ask_pythons(names)
	local script = tern.plugin.dir .. "/helpers/doctor.py"
	local runs = {}
	for _, name in ipairs(names) do
		local argv = table.clone(name)
		for _, word in ipairs({ "-I", "-B", script, DATA }) do table.insert(argv, word) end
		table.insert(runs, argv)
	end
	first_answer(runs, DOCTOR_MS, function(res)
		if res.status ~= 0 or res.timed_out then return nil end
		local found, line = last_line_json(res.stdout)
		if found and type(found.python_path) == "string" and found.python_path ~= "" then
			return { path = found.python_path, text = line }
		end
		return nil
	end, function(answer)
		if answer then
			keep_answer(answer.text)
			set_python(answer.path)
			checking = false
			log("machine check: a Python answered; ctx.paths set")
		else
			without_python()
		end
	end)
end

local function run_doctor()
	local okm, marked = pcall(tern.fs.exists, TEST_MARK)
	if okm and marked then
		local okr, raw = pcall(tern.fs.read, DOCTOR_FILE, 65536)
		local okd, found = false, nil
		if okr then okd, found = pcall(tern.json.decode, raw) end
		if okd and type(found) == "table" then keep_answer(raw) end
		set_python(okd and type(found) == "table" and found.python_path or nil)
		checking = false
		log("machine check: test mode, doctor.json as written, python " .. tostring(ctx.paths ~= nil))
		return
	end
	local okt, test_raw = pcall(tern.fs.read, MAC_TEST, 65536)
	local test = nil
	if okt and test_raw then
		local okj, t = pcall(tern.json.decode, test_raw)
		test = okj and type(t) == "table" and t or nil
	end
	if OS ~= "macos" and not test then return ask_pythons(python_names()) end
	local tools = test and test.xcode_select or { "/usr/bin/xcode-select", "-p" }
	local folders = test and test.path or nil
	if not folders then
		folders = {}
		for dir in tostring(tern.getenv("PATH") or ""):gmatch("[^:]+") do table.insert(folders, dir) end
	end
	local system = tostring(test and test.system_bin or "/usr/bin"):gsub("/+$", "")
	first_answer({ tools }, TOOLS_MS, function(res)
		if res.status == 0 and not res.timed_out then return true end
		return nil
	end, function(has_tools)
		if has_tools then return ask_pythons({ { "python3" }, { "python" } }) end
		local names, left = {}, {}
		for _, name in ipairs({ "python3", "python" }) do
			for _, dir in ipairs(folders) do
				local d = tostring(dir):gsub("/+$", "")
				local oke, there = pcall(tern.fs.exists, d .. "/" .. name)
				if oke and there then
					if d == system then table.insert(left, name) else table.insert(names, { d .. "/" .. name }) end
					break
				end
			end
		end
		if #left > 0 then
			log("machine check: Apple's command line tools are not on this Mac, so " .. table.concat(left, " and ")
				.. " in " .. system .. (#left > 1 and " are" or " is") .. " left out: running "
				.. (#left > 1 and "them" or "it") .. " asks to install the tools")
		else
			log("machine check: Apple's command line tools are not on this Mac, and no Python is in " .. system)
		end
		ask_pythons(names)
	end)
end

-- Starts a check unless one is running; returns at once.
local began = 0
local function check_machine()
	-- a check whose runs never answered (each is cut at its limit) counts as ended after 2 minutes
	if checking and tern.now() - began < 120000 then return false end
	checking, began = true, tern.now()
	checks = checks + 1
	log("machine check " .. checks .. " starts")
	local ok, err = pcall(run_doctor)
	if not ok then
		checking = false
		log("machine check failed: " .. tostring(err))
	end
	return true
end
ctx.check_machine = check_machine

-- Whether a check is still running: the setup page reads it at each look after "Check again", so
-- it can tell a check that found nothing new from one that has not ended yet.
local function check_running()
	return checking and tern.now() - began < 120000
end
ctx.check_running = check_running

-- A setup page's ask left by a Tern closed before the window half claimed it goes at load while
-- nothing is set up, so a fresh or put-back plugin's data folder holds no file of its own.
if modules.record and modules.record.set_up and not modules.record.set_up() then
	local oka, left = pcall(tern.fs.exists, DATA .. "/setup-ask.json")
	if oka and left then pcall(tern.fs.remove, DATA .. "/setup-ask.json") end
end

check_machine()

-- A test's road to the call, armed only while the marker file check-machine-test-mode sits in
-- the data folder at load (only a test writes it): each new { "n" } in check-machine-test-in.json
-- calls ctx.check_machine() once and writes { "n", "started" } to check-machine-test-out.json.
local okc, armed = pcall(tern.fs.exists, DATA .. "/check-machine-test-mode")
if okc and armed then
	local seen = nil
	local function look()
		local okr, raw = pcall(tern.fs.read, DATA .. "/check-machine-test-in.json", 4096)
		local okj, asked = false, nil
		if okr and raw then okj, asked = pcall(tern.json.decode, raw) end
		if okj and type(asked) == "table" and asked.n ~= nil and asked.n ~= seen then
			seen = asked.n
			local started = ctx.check_machine()
			pcall(tern.fs.write, DATA .. "/check-machine-test-out.json",
				tern.json.encode({ n = asked.n, started = started }) .. "\n")
		end
		tern.timer(500, look)
	end
	tern.timer(500, look)
end

-- The setup page is the setup module's block. If that module did not load or failed, a plain
-- page stands in, so "Open setup" still opens a page that says what happened. It reads nothing,
-- so it claims nothing about what has changed; it shows this half's last log lines, from memory,
-- because with nothing set up no log is written.
local STAND_IN_LINES = 12
local okd, errd = true, nil
if not ran.setup then
	okd, errd = pcall(tern.block.define, "setup", {
		font = "sans",
		init = function(_cx, _args, _saved) return {} end,
		view = function(_state)
			local rows = {
				tern.ui.text({ tern.ui.span("AI Event Rings: the setup page did not load.") }),
				tern.ui.text({ tern.ui.span("This page cannot say what the look has changed.") }),
				tern.ui.text({ tern.ui.span("Install the plugin again with the update line on its"
					.. " GitHub page, then open setup.") }),
				tern.ui.text({ tern.ui.span("The plugin's last log lines:") }),
			}
			for i = math.max(1, #lines - STAND_IN_LINES + 1), #lines do
				table.insert(rows, tern.ui.text({ tern.ui.span(lines[i]) }))
			end
			return { main = tern.ui.col(rows) }
		end,
		title = function(_state) return "AI Event Rings setup" end,
	})
	if not okd then log("setup block failed: " .. tostring(errd)) end
end

log("host start: rings " .. tostring(modules.rings ~= nil) .. ", vitals "
	.. tostring(modules.vitals ~= nil) .. ", record " .. tostring(modules.record ~= nil)
	.. ", setup module " .. tostring(ran.setup == true) .. ", setup " .. tostring(okd))
