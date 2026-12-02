-- Copyright (c) 2026 MadaHaz. MIT License, see the LICENSE file.
-- Thresher core logic: naming and the auto-record state machine.
-- Pure Lua 5.1 with no obslua dependency, so it can be tested outside OBS.

local M = {}

M.DATE_FORMAT = "%CCYY-%MM-%DD %hh-%mm-%ss"
M.DESKTOP_NAME = "Desktop"

M.DEFAULT_IGNORE = {
	"chrome.exe", "msedge.exe", "firefox.exe",
	"vlc.exe", "mpc-hc64.exe", "mpv.exe",
	"explorer.exe", "steamwebhelper.exe", "Discord.exe", "obs64.exe",
}

-- Windows apps that are never games but that Game Capture tries to hook.
-- Always ignored, so they reach users who have edited their own list.
M.ALWAYS_IGNORE = { "LockApp.exe", "SnippingTool.exe" }

---------------------------------------------------------------------------
-- Naming
---------------------------------------------------------------------------

local function trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end
M.trim = trim

-- "C:\Games\Overwatch.exe" -> "Overwatch.exe"
function M.basename(path)
	if not path then return "" end
	return path:match("([^/\\]+)$") or path
end

-- "Overwatch.exe" -> "Overwatch"
function M.exe_to_name(exe)
	local base = M.basename(exe)
	return (base:gsub("%.[eE][xX][eE]$", ""))
end

-- Parses "exe=Name" lines (blank lines and lines starting with # are skipped).
-- Keys are lower-cased so lookups are case-insensitive.
function M.parse_mapping(text)
	local map = {}
	for line in (text or ""):gmatch("[^\r\n]+") do
		line = trim(line)
		if line ~= "" and line:sub(1, 1) ~= "#" then
			local k, v = line:match("^(.-)%s*=%s*(.+)$")
			if k and k ~= "" then
				map[k:lower()] = trim(v)
			end
		end
	end
	return map
end

-- Splits a list separated by newlines or commas, keeping order and spelling
-- and dropping duplicates (compared case-insensitively).
function M.split_list(text)
	local list, seen = {}, {}
	for item in (text or ""):gmatch("[^\r\n,]+") do
		item = trim(item)
		if item ~= "" and not seen[item:lower()] then
			seen[item:lower()] = true
			list[#list + 1] = item
		end
	end
	return list
end

-- Parses a list separated by newlines or commas into a lower-cased set.
function M.parse_list(text)
	local set = {}
	for _, item in ipairs(M.split_list(text)) do set[item:lower()] = true end
	return set
end

-- Parses Thresher's ignored-apps.txt: one executable per line, # for comments.
-- Lines that aren't a plain "name.exe" are skipped, so a damaged file adds nothing.
function M.parse_ignore_file(text)
	local set = {}
	for line in (text or ""):gmatch("[^\r\n]+") do
		line = trim(line)
		if line:sub(1, 1) ~= "#" and line:match("^[^%c<>:\"/\\|%?%*]+%.[eE][xX][eE]$") then
			set[line:lower()] = true
		end
	end
	return set
end

-- Everything ignored: the OBS script's list, Thresher's file and ALWAYS_IGNORE.
function M.ignore_set(obs_text, file_text)
	local set = M.parse_list(obs_text)
	for exe in pairs(M.parse_ignore_file(file_text)) do set[exe] = true end
	for _, exe in ipairs(M.ALWAYS_IGNORE) do set[exe:lower()] = true end
	return set
end

function M.is_ignored(exe, ignore_set)
	if not exe or exe == "" then return false end
	return ignore_set[M.basename(exe):lower()] == true
end

local RESERVED = {
	CON = true, PRN = true, AUX = true, NUL = true,
	COM1 = true, COM2 = true, COM3 = true, COM4 = true, COM5 = true,
	COM6 = true, COM7 = true, COM8 = true, COM9 = true,
	LPT1 = true, LPT2 = true, LPT3 = true, LPT4 = true, LPT5 = true,
	LPT6 = true, LPT7 = true, LPT8 = true, LPT9 = true,
}

-- Makes a name safe for a Windows filename and for OBS's filename formatting.
-- '%' is removed because OBS treats it as a format specifier.
function M.sanitize_filename(name)
	name = (name or ""):gsub('[<>:"/\\|%?%*%%]', ""):gsub("%c", "")
	name = trim(name:gsub("%s+", " "))
	name = name:gsub("[%. ]+$", "")
	if RESERVED[name:upper()] then name = name .. "_" end
	if name == "" then name = "Unknown" end
	return name
end

-- Executable -> display name, applying the user's mapping table first.
function M.game_name(exe, mapping)
	local base = M.basename(exe)
	local mapped = mapping and mapping[base:lower()]
	return M.sanitize_filename(mapped or M.exe_to_name(base))
end

-- The OBS FilenameFormatting value for a recording of `name`.
function M.filename_format(name, subfolders)
	if subfolders then
		return name .. "/" .. name .. " " .. M.DATE_FORMAT
	end
	return name .. " " .. M.DATE_FORMAT
end

-- "F:/Recordings/OBS/Game/Game 2026-10-08 20-15-03.mp4" -> "...20-15-03.json"
function M.sidecar_path(video_path)
	if not video_path or video_path == "" then return nil end
	local stem = video_path:match("^(.*)%.[^./\\]+$") or video_path
	return stem .. ".json"
end

-- Parses a Window Capture "window" setting. OBS stores it as
-- "title:class:exe" with '#' escaped as "#22" and ':' as "#3A".
-- Returns { title, class, exe } or nil when there is no executable.
function M.parse_window_string(s)
	if not s or s == "" then return nil end
	local parts = {}
	for p in (s .. ":"):gmatch("([^:]*):") do
		parts[#parts + 1] = (p:gsub("#3A", ":"):gsub("#22", "#"))
	end
	local exe = parts[3]
	if not exe or exe == "" then return nil end
	return { title = parts[1] or "", class = parts[2] or "", exe = exe }
end

-- The inverse of parse_window_string: builds a Window Capture "window" setting.
function M.encode_window_string(title, class, exe)
	local function esc(s) return ((s or ""):gsub("#", "#22"):gsub(":", "#3A")) end
	return esc(title) .. ":" .. esc(class) .. ":" .. esc(exe)
end

---------------------------------------------------------------------------
-- Detection tracker
--
-- Merges what the capture sources report into one "the game that's
-- running". Game Capture wins when it has hooked something; otherwise the
-- Window Capture that found its window first. Ignored executables are
-- skipped, so a fullscreen browser hooked by Game Capture doesn't hide a
-- game that a Window Capture source can see.
---------------------------------------------------------------------------

local Tracker = {}
Tracker.__index = Tracker

function M.new_tracker()
	local t = setmetatable({}, Tracker)
	t.game = nil      -- { exe, title, key } from Game Capture's hooked signal
	t.windows = {}    -- key -> { exe, title, key, seq } for Window Capture sources
	t.seq = 0
	t.applied = nil   -- lower-cased exe last reported by poll(), or nil
	return t
end

-- Game Capture hooked (exe ~= nil) or unhooked (exe == nil).
function Tracker:set_game(exe, title, key)
	if exe then
		self.game = { exe = M.basename(exe), title = title or "", key = key or "Game Capture" }
	else
		self.game = nil
	end
end

-- seen: list of { key, exe, title } for Window Capture sources that currently
-- show their window. Sources missing from the list are dropped.
function Tracker:set_windows(seen)
	local nextw = {}
	for _, w in ipairs(seen) do
		local exe = M.basename(w.exe)
		local old = self.windows[w.key]
		if old and old.exe:lower() == exe:lower() then
			old.title = w.title or ""
			nextw[w.key] = old
		else
			self.seq = self.seq + 1
			nextw[w.key] = { exe = exe, title = w.title or "", key = w.key, seq = self.seq }
		end
	end
	self.windows = nextw
end

-- The entry that should drive recording, and "game" or "window".
function Tracker:effective(ignore)
	ignore = ignore or {}
	if self.game and not M.is_ignored(self.game.exe, ignore) then
		return self.game, "game"
	end
	local best = nil
	for _, w in pairs(self.windows) do
		if not M.is_ignored(w.exe, ignore) and (not best or w.seq < best.seq) then
			best = w
		end
	end
	if best then return best, "window" end
	return nil, nil
end

-- Returns entry, via, changed. changed is true when the effective executable
-- differs from the last poll (including going to or from nothing); the glue
-- then calls on_hook or on_unhook. Switching sources for the same game is
-- not a change.
function Tracker:poll(ignore)
	local e, via = self:effective(ignore)
	local key = e and e.exe:lower() or nil
	local changed = key ~= self.applied
	self.applied = key
	return e, via, changed
end

-- Forgets the last poll so the next one reports a change if anything is
-- detected (used when settings change).
function Tracker:reset_applied()
	self.applied = nil
end

---------------------------------------------------------------------------
-- Time and JSON
---------------------------------------------------------------------------

-- ISO 8601 local time with UTC offset, e.g. 2026-10-08T20:15:03+01:00.
function M.iso_local(t)
	-- Read the UTC fields back as local time (same DST flag); the gap is the offset.
	local ut = os.date("!*t", t)
	ut.isdst = os.date("*t", t).isdst
	local offset = math.floor(os.difftime(t, os.time(ut)) / 60 + 0.5) * 60
	local sign = offset < 0 and "-" or "+"
	offset = math.abs(offset)
	return os.date("%Y-%m-%dT%H:%M:%S", t)
		.. string.format("%s%02d:%02d", sign, math.floor(offset / 3600), math.floor(offset % 3600 / 60))
end

local function json_string(s)
	return '"' .. s:gsub('[%c"\\]', function(c)
		local esc = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
		return esc[c] or string.format("\\u%04x", c:byte())
	end) .. '"'
end

-- Encodes a flat table with an explicit key order (pretty-printed).
function M.json_encode(obj, keys)
	local parts = {}
	for _, k in ipairs(keys) do
		local v = obj[k]
		local enc
		if v == nil then
			enc = "null"
		elseif type(v) == "boolean" then
			enc = tostring(v)
		elseif type(v) == "number" then
			enc = tostring(v)
		else
			enc = json_string(tostring(v))
		end
		parts[#parts + 1] = "  " .. json_string(k) .. ": " .. enc
	end
	return "{\n" .. table.concat(parts, ",\n") .. "\n}\n"
end

M.SIDECAR_KEYS = { "game", "executable", "window_title", "start", "end", "manual", "trigger", "obs_version", "thresher_version" }

local function json_list(items)
	local parts = {}
	for i, v in ipairs(items) do parts[i] = json_string(v) end
	return "[" .. table.concat(parts, ", ") .. "]"
end

-- The status file the script leaves for Thresher, so it can show the
-- entries that are only in the OBS script's settings, and a game that
-- auto-detect couldn't capture. capture is nil or { state, game, executable }.
function M.status_json(version, ignored, capture)
	local cap = "null"
	if capture then
		cap = "{ "
			.. '"state": ' .. json_string(capture.state) .. ", "
			.. '"game": ' .. json_string(capture.game) .. ", "
			.. '"executable": ' .. json_string(capture.executable) .. " }"
	end
	return "{\n"
		.. '  "version": ' .. json_string(version) .. ",\n"
		.. '  "ignored": ' .. json_list(ignored) .. ",\n"
		.. '  "always_ignored": ' .. json_list(M.ALWAYS_IGNORE) .. ",\n"
		.. '  "capture": ' .. cap .. "\n"
		.. "}\n"
end

---------------------------------------------------------------------------
-- Auto-detect: games Game Capture can't hook
--
-- OBS has no "hook failed" signal. Instead, a fullscreen foreground window
-- that nothing has detected for HOOK_WAIT seconds is handed to a Window
-- Capture source of the script's own. If that has no picture after
-- WINDOW_PICTURE_WAIT seconds, the user is told once for that game session
-- (one run of the game's process).
--
-- step() takes what the glue sees each second:
--   fg        the foreground window, or nil:
--             { pid, exe, title, class, fullscreen }
--   detected  a capture source already detects a game (tracker:effective)
--   picture   the script's Window Capture source has a picture
--   alive     the process it was pointed at is still running
--   target    executable the source points at now ("" for none)
-- and returns actions:
--   { type = "point", exe, title, class }   aim the source at this window
--   { type = "clear" }                      aim the source at nothing
--   { type = "failed", game, exe }          tell the user it can't be captured
---------------------------------------------------------------------------

M.HOOK_WAIT = 15
M.WINDOW_PICTURE_WAIT = 5

-- Apps OBS's Game Capture refuses to hook in "any fullscreen application"
-- mode (the list in OBS's win-capture plugin), and OBS itself. Auto-detect
-- skips them too: they are Windows, launchers and browsers, not games.
M.OBS_REFUSED = {
	"explorer.exe", "steam.exe", "battle.net.exe", "galaxyclient.exe", "skype.exe",
	"uplay.exe", "origin.exe", "devenv.exe", "taskmgr.exe", "chrome.exe", "discord.exe",
	"firefox.exe", "systemsettings.exe", "applicationframehost.exe", "shellexperiencehost.exe",
	"winstore.app.exe", "searchui.exe", "lockapp.exe",
	"windowsinternal.composableshell.experiences.textinput.inputapp.exe",
	"obs64.exe", "obs32.exe",
}

-- Window classes of the desktop and taskbar, which can cover a monitor.
M.SHELL_CLASSES = { Progman = true, WorkerW = true, Shell_TrayWnd = true, Shell_SecondaryTrayWnd = true }

local REFUSED = {}
for _, exe in ipairs(M.OBS_REFUSED) do REFUSED[exe] = true end

-- Whether a window fills its monitor, to within FULLSCREEN_SLACK pixels on
-- each edge like OBS's Game Capture. rect and monitor are
-- { left, top, right, bottom }. A maximized window with a title bar covers
-- the monitor when the taskbar hides itself, but isn't fullscreen.
M.FULLSCREEN_SLACK = 2

function M.is_fullscreen(rect, monitor, minimized, maximized, caption)
	if minimized or not rect or not monitor then return false end
	if monitor.right <= monitor.left or monitor.bottom <= monitor.top then return false end
	if maximized and caption then return false end
	local k = M.FULLSCREEN_SLACK
	return rect.left <= monitor.left + k and rect.top <= monitor.top + k
		and rect.right >= monitor.right - k and rect.bottom >= monitor.bottom - k
end

-- Whether auto-detect may consider this window at all.
function M.autodetect_candidate(fg, ignore)
	if not fg or not fg.fullscreen or not fg.exe or fg.exe == "" then return false end
	if M.SHELL_CLASSES[fg.class or ""] then return false end
	local base = M.basename(fg.exe):lower()
	return not REFUSED[base] and not M.is_ignored(base, ignore or {})
end

local Detect = {}
Detect.__index = Detect

function M.new_autodetect()
	local d = setmetatable({}, Detect)
	d.candidate = nil -- { pid, exe, title, class, since } waiting out HOOK_WAIT
	d.pointed = nil   -- { pid, exe, game, at, state, notified } the source's game session
	return d
end

local function same_exe(a, b)
	return a and b and M.basename(a):lower() == M.basename(b):lower()
end

function Detect:step(input, now, ignore, mapping)
	local actions = {}
	ignore = ignore or {}
	local p = self.pointed

	-- Never leave the source on an app that is now ignored.
	if input.target and input.target ~= "" and M.is_ignored(input.target, ignore) then
		actions[#actions + 1] = { type = "clear" }
		if p and same_exe(p.exe, input.target) then self.pointed, p = nil, nil end
	end

	-- The game session ended. The source keeps the window, so the next run
	-- of the same game is captured straight away.
	if p and not input.alive then self.pointed, p = nil, nil end

	if p then
		-- A late Game Capture hook counts as captured too.
		if input.picture or input.detected then
			p.state = "capturing"
		elseif p.state == "waiting" and now - p.at >= M.WINDOW_PICTURE_WAIT then
			p.state = "failed"
			if not p.notified then
				p.notified = true
				actions[#actions + 1] = { type = "failed", game = p.game, exe = p.exe }
			end
		end
	end

	local fg = input.fg
	local eligible = not input.detected and M.autodetect_candidate(fg, ignore)
		and not (p and same_exe(p.exe, fg.exe))
	if not eligible then
		self.candidate = nil
		return actions
	end
	local c = self.candidate
	if not c or c.pid ~= fg.pid or not same_exe(c.exe, fg.exe) then
		self.candidate = { pid = fg.pid, exe = fg.exe, since = now }
		return actions
	end
	if now - c.since < M.HOOK_WAIT then return actions end

	self.candidate = nil
	local exe = M.basename(fg.exe)
	self.pointed = {
		pid = fg.pid, exe = exe, game = M.game_name(exe, mapping), at = now, state = "waiting",
	}
	actions[#actions + 1] = { type = "point", exe = exe, title = fg.title or "", class = fg.class or "" }
	return actions
end

-- What the status file reports: nil, or { state, game, executable } where
-- state is "waiting", "capturing" or "failed".
function Detect:status()
	local p = self.pointed
	if not p then return nil end
	return { state = p.state, game = p.game, executable = p.exe }
end

-- The process the source was pointed at, so the glue can check it's alive.
function Detect:pointed_pid()
	return self.pointed and self.pointed.pid
end

---------------------------------------------------------------------------
-- State machine
--
-- Inputs are events; outputs are lists of actions for the OBS glue to run:
--   { type = "start" }                     call obs_frontend_recording_start()
--   { type = "stop" }                      call obs_frontend_recording_stop()
--   { type = "sidecar", data = {...} }     write the JSON next to the video
--   { type = "warn", game = "..." }        tell the user nothing is being captured
--
-- Recordings the script starts are "auto": they stop after the game unhooks
-- (plus a grace period) and are split when a different game hooks.
-- Recordings the user starts by hand are "manual" and never stopped; if no
-- capture source has a picture they only get a warning.
---------------------------------------------------------------------------

local Machine = {}
Machine.__index = Machine

-- opts: grace (seconds), enabled (bool), ignore (set), mapping (table)
function M.new_machine(opts)
	local m = setmetatable({}, Machine)
	m.grace = opts.grace or 10
	m.enabled = opts.enabled ~= false
	m.ignore = opts.ignore or {}
	m.mapping = opts.mapping or {}
	m.hooked = nil         -- { exe, title, game } of the currently hooked game
	m.recording = false    -- an OBS recording is active (or starting)
	m.current = nil        -- info for the active recording
	m.stop_deadline = nil  -- time at which an auto recording stops
	m.auto_requested = nil -- time we called start; cleared by STARTING
	m.start_after_stop = false -- start a new auto recording once the stop lands
	m.stopping = false
	m.dark_since = nil     -- time since which no capture source has had a picture
	return m
end

local function request_stop(self, actions)
	self.stop_deadline = nil
	if not self.stopping then
		self.stopping = true
		actions[#actions + 1] = { type = "stop" }
	end
end

-- Returns actions: an auto recording of an app that is now ignored stops.
function Machine:configure(opts, now)
	local actions = {}
	if opts.grace then self.grace = opts.grace end
	if opts.enabled ~= nil then self.enabled = opts.enabled end
	if opts.mapping then self.mapping = opts.mapping end
	if opts.ignore then
		self.ignore = opts.ignore
		if self.hooked and M.is_ignored(self.hooked.exe, self.ignore) then
			self.hooked = nil
			self.start_after_stop = false
		end
		local cur = self.current
		if self.recording and cur and not cur.manual and M.is_ignored(cur.exe, self.ignore) then
			self.start_after_stop = false
			request_stop(self, actions)
		end
	end
	if self.hooked then
		self.hooked.game = M.game_name(self.hooked.exe, self.mapping)
	end
	return actions
end

-- If OBS refuses to start (bad path, low disk), STARTING never fires; give up
-- waiting after this many seconds so later hooks can try again.
M.START_TIMEOUT = 15

-- An auto recording stops after the grace period with no picture, but never
-- sooner than this, so a re-hook or alt-tab doesn't split it.
M.MIN_PICTURE_WAIT = 5
-- A manual recording with no picture for this long gets one warning.
M.MANUAL_WARN_AFTER = 30

-- via -> sidecar trigger. "auto" is the Window Capture source auto-detect aims.
local TRIGGERS = { game = "game_capture", window = "window_capture", auto = "auto_window_capture" }

local function request_start(self, actions, now)
	self.auto_requested = now
	self.requested_via = self.hooked and self.hooked.via
	actions[#actions + 1] = { type = "start" }
end

-- A capture source found a game. via is "game" (Game Capture, the default),
-- "window" (Window Capture) or "auto" (auto-detect's Window Capture).
function Machine:on_hook(exe, title, now, via)
	local actions = {}
	if M.is_ignored(exe, self.ignore) then
		return actions, "ignored"
	end
	local game = M.game_name(exe, self.mapping)
	self.hooked = { exe = M.basename(exe), title = title or "", game = game, via = via or "game" }
	if not self.enabled then
		return actions, "disabled"
	end

	if not self.recording then
		if not self.auto_requested then request_start(self, actions, now) end
		return actions, "start"
	end

	if not self.current or self.current.manual then
		return actions, "manual-recording"
	end

	if self.stopping then
		-- Already stopping (game switch or grace expired): record again afterwards.
		self.start_after_stop = true
		return actions, "restart-after-stop"
	end

	if self.current.game == game then
		self.stop_deadline = nil
		return actions, "rehook"
	end

	-- A different game: split the recording.
	self.start_after_stop = true
	request_stop(self, actions)
	return actions, "switch"
end

-- The game capture source unhooked.
function Machine:on_unhook(now)
	self.hooked = nil
	self.start_after_stop = false
	if self.recording and self.current and not self.current.manual and not self.stopping then
		self.stop_deadline = now + self.grace
		return {}, "grace"
	end
	return {}, "idle"
end

-- Called periodically.
function Machine:on_tick(now)
	local actions = {}
	if self.stop_deadline and now >= self.stop_deadline then
		request_stop(self, actions)
	end
	if self.auto_requested and not self.recording and now - self.auto_requested >= M.START_TIMEOUT then
		self.auto_requested = nil
	end
	return actions
end

-- Called periodically with whether any capture source has a picture. Only
-- capture sources count, so a dark game scene or loading screen still does.
function Machine:on_picture(has, now)
	local actions = {}
	local cur = self.current
	if has or not self.recording or not cur or self.stopping then
		self.dark_since = nil
		return actions
	end
	self.dark_since = self.dark_since or now
	local dark = now - self.dark_since
	if cur.manual then
		if not cur.warned and dark >= M.MANUAL_WARN_AFTER then
			cur.warned = true
			actions[#actions + 1] = { type = "warn", game = cur.game }
		end
	elseif dark >= math.max(self.grace, M.MIN_PICTURE_WAIT) then
		self.start_after_stop = false
		request_stop(self, actions)
	end
	return actions
end

-- OBS is about to start recording (auto or manual). Returns the info used to
-- name the file; the glue sets FilenameFormatting from info.game.
function Machine:on_recording_starting(now)
	local manual = self.auto_requested == nil
	self.auto_requested = nil
	self.recording = true
	self.stopping = false
	self.stop_deadline = nil
	self.dark_since = nil
	local h = self.hooked
	self.current = {
		game = h and h.game or M.DESKTOP_NAME,
		exe = h and h.exe or "",
		title = h and h.title or "",
		manual = manual,
		trigger = manual and "manual" or TRIGGERS[self.requested_via] or TRIGGERS.game,
		start = now,
	}
	self.requested_via = nil
	-- The game unhooked between our start request and OBS starting: nothing
	-- will unhook again to stop this one, so start the grace period now.
	if not manual and not h then
		self.stop_deadline = now + self.grace
	end
	return self.current
end

-- OBS started recording without a STARTING event we saw (e.g. script
-- loaded mid-recording). Treat it as manual.
function Machine:adopt_recording(now)
	self.recording = true
	self.current = { game = M.DESKTOP_NAME, exe = "", title = "", manual = true, start = now, adopted = true }
end

-- OBS failed to start or the user stopped it, or a stop we asked for landed.
function Machine:on_recording_stopped(now, obs_version)
	local actions = {}
	local cur = self.current
	self.recording = false
	self.stopping = false
	self.stop_deadline = nil
	self.current = nil
	self.auto_requested = nil

	if cur and not cur.adopted then
		actions[#actions + 1] = {
			type = "sidecar",
			data = {
				game = cur.game,
				executable = cur.exe,
				window_title = cur.title,
				start = M.iso_local(cur.start),
				["end"] = M.iso_local(now),
				manual = cur.manual,
				trigger = cur.trigger,
				obs_version = obs_version,
			},
		}
	end

	if self.start_after_stop and self.hooked and self.enabled then
		request_start(self, actions, now)
	end
	self.start_after_stop = false
	return actions
end

-- The user (or another plugin) asked for the stop: remember it so we don't
-- issue a second stop.
function Machine:on_recording_stopping()
	self.stopping = true
	self.stop_deadline = nil
end

return M
