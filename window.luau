-- AI Event Rings, window half. It runs in each Tern window.
--
-- How a sibling file loads, read on Tern 0.9.26, the same in both halves:
--   require("./rings")       loads rings.luau beside this file          (works)
--   require("./sub/name")    loads sub/name.luau                         (works)
--   a module's own require("./x") resolves beside that module's file    (works)
--   require("rings"), require("@self/rings"), require("./rings.luau"),
--   require(<absolute path>) all raise ("must start with ./, ../, or @" / "could not resolve")
--   a second require of the same name gives back the same table (cached per VM).
-- So every entry file loads its modules as require("./<name>"), each under pcall.
--
-- It loads commands, rings, vitals, record, setup and version, each under pcall, then runs each one's window(ctx) under
-- pcall: a part that fails is written to the log and the rest of the plugin stands. The frames,
-- bars and sheets themselves are the manifest's `styles`, which Tern applies with no code
-- running, on the desk and on the phone; this file adds no sheet and changes none of Tern's words.
local tern = tern or require("tern")

local DATA = tern.plugin.data
local LOG = DATA .. "/window-log.txt"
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

local ORDER = { "commands", "rings", "vitals", "record", "setup", "version" }

local modules = {}
for _, name in ipairs(ORDER) do
	modules[name] = load(name)
end

-- `paths` is { python = <full path> } once doctor.json (the host half's machine check) names a
-- Python, else nil. This half has its own ctx, so it reads doctor.json itself, at its start and
-- again whenever the file changes; each part reads ctx.paths at its next call.
-- A Python the file names that is no longer there counts as none: the host half's check ran
-- while the daemon was up, and the Python can go after it (uninstalled, or its folder moved).
-- Started anyway, Tern's process.run raises, and a window that restarts runs the rings tab's
-- put-back at once (4.4a4, 7 Dec 2026). Whether it is there is looked at again each time, so
-- the same file naming a Python that comes back sets it.
local DOCTOR_FILE = DATA .. "/doctor.json"
local DOCTOR_MS = 2000
local ctx = { data = DATA, paths = nil, rings = modules.rings, vitals = modules.vitals,
	record = modules.record }

local doctor_raw, doctor_there = nil, nil
local function follow_doctor()
	local ok, raw = pcall(tern.fs.read, DOCTOR_FILE, 65536)
	raw = ok and raw or ""
	local okd, found = pcall(tern.json.decode, raw)
	local path = okd and type(found) == "table" and found.python_path or nil
	if type(path) ~= "string" or path == "" then path = nil end
	local there = false
	if path then
		local oke, is = pcall(tern.fs.exists, path)
		there = oke and is == true
	end
	if raw == doctor_raw and there == doctor_there then return end
	doctor_raw, doctor_there = raw, there
	ctx.paths = there and { python = path } or nil
	log("doctor.json read: python " .. tostring(ctx.paths ~= nil)
		.. ((path and not there) and ", the Python it names is not there" or ""))
end
local function watch_doctor()
	tern.timer(DOCTOR_MS, watch_doctor)
	local ok, err = pcall(follow_doctor)
	if not ok then log("doctor.json read failed: " .. tostring(err)) end
end
watch_doctor()

for _, name in ipairs(ORDER) do
	local mod = modules[name]
	if mod and type(mod.window) == "function" then
		local ok, err = pcall(mod.window, ctx)
		if not ok then log(name .. ".window failed: " .. tostring(err)) end
	end
end

log("window start: commands " .. tostring(modules.commands ~= nil) .. ", rings "
	.. tostring(modules.rings ~= nil) .. ", vitals " .. tostring(modules.vitals ~= nil))
