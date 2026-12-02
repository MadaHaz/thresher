-- Run from the repo root:  lua obs-script/tests/test_core.lua
local dir = (arg and arg[0] or ""):match("^(.*[/\\])tests[/\\]") or "obs-script/"
local core = dofile(dir .. "thresher_core.lua")

-- The tests use small made-up times. Near 1970 they go negative in timezones
-- ahead of UTC, which Windows' C runtime rejects, so format them in 2026.
local iso_local = core.iso_local
core.iso_local = function(t) return iso_local(1790000000 + t) end

local passed, failed = 0, 0

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		passed = passed + 1
	else
		failed = failed + 1
		print("FAIL " .. name .. ": " .. tostring(err))
	end
end

local function eq(a, b, msg)
	if a ~= b then
		error((msg or "") .. " expected " .. tostring(b) .. ", got " .. tostring(a), 2)
	end
end

local function types(actions)
	local t = {}
	for _, a in ipairs(actions) do t[#t + 1] = a.type end
	return table.concat(t, ",")
end

local function new()
	return core.new_machine({
		grace = 10,
		ignore = core.parse_list(table.concat(core.DEFAULT_IGNORE, "\n")),
		mapping = core.parse_mapping("Overwatch.exe=Overwatch 2\n# comment\nRDR2.exe = Red Dead Redemption 2"),
	})
end

-- Simulates OBS honoring a start: STARTING then STARTED.
local function obs_start(m, now)
	return m:on_recording_starting(now)
end

-- Simulates OBS honoring a stop: STOPPING then STOPPED.
local function obs_stop(m, now)
	m:on_recording_stopping()
	return m:on_recording_stopped(now, "32.1.0")
end

---------------------------------------------------------------------------
-- Naming

test("exe_to_name strips .exe and path", function()
	eq(core.exe_to_name("Overwatch.exe"), "Overwatch")
	eq(core.exe_to_name([[C:\Games\Hades\Hades.EXE]]), "Hades")
	eq(core.exe_to_name("no_extension"), "no_extension")
end)

test("mapping is case-insensitive and trims", function()
	local map = core.parse_mapping("Overwatch.exe=Overwatch 2\n\n  rdr2.EXE  =  Red Dead  \n#x.exe=nope")
	eq(core.game_name("overwatch.exe", map), "Overwatch 2")
	eq(core.game_name("RDR2.exe", map), "Red Dead")
	eq(core.game_name("x.exe", map), "x")
end)

test("sanitize removes reserved characters", function()
	eq(core.sanitize_filename('Half-Life: Alyx?'), "Half-Life Alyx")
	eq(core.sanitize_filename('a<b>c"d/e\\f|g*h%i'), "abcdefghi")
	eq(core.sanitize_filename("  spaced   out  "), "spaced out")
	eq(core.sanitize_filename("trailing..."), "trailing")
	eq(core.sanitize_filename("con"), "con_")
	eq(core.sanitize_filename("???"), "Unknown")
	eq(core.sanitize_filename("tab\there"), "tabhere")
end)

test("is_ignored matches basename case-insensitively", function()
	local set = core.parse_list("chrome.exe, VLC.exe\nmpv.exe")
	eq(core.is_ignored("Chrome.exe", set), true)
	eq(core.is_ignored([[C:\Program Files\VideoLAN\vlc.exe]], set), true)
	eq(core.is_ignored("Hades.exe", set), false)
	eq(core.is_ignored("", set), false)
end)

test("filename_format with and without subfolders", function()
	eq(core.filename_format("Overwatch", true), "Overwatch/Overwatch %CCYY-%MM-%DD %hh-%mm-%ss")
	eq(core.filename_format("Overwatch", false), "Overwatch %CCYY-%MM-%DD %hh-%mm-%ss")
end)

test("sidecar_path swaps extension", function()
	eq(core.sidecar_path("F:/Recordings/OBS/Hades/Hades 2026-10-08 20-15-03.mp4"),
		"F:/Recordings/OBS/Hades/Hades 2026-10-08 20-15-03.json")
	eq(core.sidecar_path("F:/a.b/noext"), "F:/a.b/noext.json")
	eq(core.sidecar_path(""), nil)
end)

test("json_encode escapes and orders keys", function()
	local s = core.json_encode({ a = 'q"\\\n', b = true, c = nil, d = 3 }, { "a", "b", "c", "d" })
	eq(s, '{\n  "a": "q\\"\\\\\\n",\n  "b": true,\n  "c": null,\n  "d": 3\n}\n')
end)

test("iso_local has an offset", function()
	local s = iso_local(os.time())
	assert(s:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d$"), s)
end)

---------------------------------------------------------------------------
-- State machine

test("hook starts an auto recording named after the game", function()
	local m = new()
	local a, why = m:on_hook("Overwatch.exe", "Overwatch", 0)
	eq(types(a), "start"); eq(why, "start")
	local info = obs_start(m, 1)
	eq(info.game, "Overwatch 2"); eq(info.manual, false)
end)

test("duplicate hook before STARTING does not double-start", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0)
	local a = m:on_hook("Hades.exe", "", 0)
	eq(types(a), "")
end)

test("unhook stops after grace period with sidecar", function()
	local m = new()
	m:on_hook("Hades.exe", "Hades", 0); obs_start(m, 0)
	local _, why = m:on_unhook(100)
	eq(why, "grace")
	eq(types(m:on_tick(105)), "")
	eq(types(m:on_tick(110)), "stop")
	eq(types(m:on_tick(111)), "") -- no second stop
	local a = obs_stop(m, 112)
	eq(types(a), "sidecar")
	eq(a[1].data.game, "Hades"); eq(a[1].data.executable, "Hades.exe")
	eq(a[1].data.manual, false); eq(a[1].data.obs_version, "32.1.0")
end)

test("quick re-hook of same game keeps recording", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	m:on_unhook(50)
	local a, why = m:on_hook("Hades.exe", "", 55)
	eq(types(a), ""); eq(why, "rehook")
	eq(types(m:on_tick(100)), "")
end)

test("different game splits the recording", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	m:on_unhook(50)
	local a, why = m:on_hook("Celeste.exe", "", 52)
	eq(types(a), "stop"); eq(why, "switch")
	a = obs_stop(m, 53)
	eq(types(a), "sidecar,start")
	eq(a[1].data.game, "Hades")
	eq(obs_start(m, 54).game, "Celeste")
end)

test("game closes while switch-stop pending cancels restart", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	m:on_hook("Celeste.exe", "", 10)
	m:on_unhook(11)
	eq(types(obs_stop(m, 12)), "sidecar")
end)

test("ignored executable does nothing", function()
	local m = new()
	local a, why = m:on_hook("chrome.exe", "YouTube", 0)
	eq(types(a), ""); eq(why, "ignored")
	eq(m.hooked, nil)
end)

test("ignored hook does not cancel grace stop", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	m:on_unhook(10)
	m:on_hook("vlc.exe", "", 12)
	eq(types(m:on_tick(20)), "stop")
end)

test("manual recording with nothing hooked is Desktop and never auto-stopped", function()
	local m = new()
	local info = obs_start(m, 0)
	eq(info.game, "Desktop"); eq(info.manual, true)
	m:on_hook("Hades.exe", "", 5)
	m:on_unhook(6)
	eq(types(m:on_tick(100)), "")
	local a = obs_stop(m, 200)
	eq(a[1].data.game, "Desktop"); eq(a[1].data.manual, true)
end)

test("manual recording while game hooked uses game name", function()
	local m = new()
	m.enabled = false
	m:on_hook("Hades.exe", "", 0)
	local info = obs_start(m, 1)
	eq(info.game, "Hades"); eq(info.manual, true)
end)

test("user stopping an auto recording does not restart it", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	eq(types(obs_stop(m, 30)), "sidecar")
	eq(types(m:on_tick(31)), "")
end)

test("disabled machine does not start", function()
	local m = new()
	m:configure({ enabled = false })
	local a, why = m:on_hook("Hades.exe", "", 0)
	eq(types(a), ""); eq(why, "disabled")
end)

test("start request that OBS ignores times out so later hooks retry", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0)
	m:on_unhook(1)
	m:on_tick(20)
	local a = m:on_hook("Hades.exe", "", 21)
	eq(types(a), "start")
end)

test("adopted recording writes no sidecar", function()
	local m = new()
	m:adopt_recording(0)
	eq(types(obs_stop(m, 10)), "")
end)

---------------------------------------------------------------------------
-- Window Capture and the tracker

test("parse_window_string decodes OBS escapes", function()
	local w = core.parse_window_string("Lords of the Fallen II#3A Beta #22 1:UnrealWindow:LOTF2-Win64-Shipping.exe")
	eq(w.title, "Lords of the Fallen II: Beta # 1")
	eq(w.class, "UnrealWindow")
	eq(w.exe, "LOTF2-Win64-Shipping.exe")
	eq(core.parse_window_string(""), nil)
	eq(core.parse_window_string(nil), nil)
	eq(core.parse_window_string("Title:Class:"), nil)
end)

local ignore = core.parse_list(table.concat(core.DEFAULT_IGNORE, "\n"))

test("tracker: window capture detects, closing the window un-detects", function()
	local t = core.new_tracker()
	t:set_windows({ { key = "LotF", exe = "LOTF2-Win64-Shipping.exe", title = "LotF" } })
	local e, via, changed = t:poll(ignore)
	eq(e.exe, "LOTF2-Win64-Shipping.exe"); eq(via, "window"); eq(changed, true)
	_, _, changed = t:poll(ignore)
	eq(changed, false, "no change on repeat poll")
	t:set_windows({})
	e, via, changed = t:poll(ignore)
	eq(e, nil); eq(changed, true)
end)

test("tracker: game capture wins over window capture", function()
	local t = core.new_tracker()
	t:set_windows({ { key = "W", exe = "A.exe" } })
	t:set_game("B.exe", "B")
	local e, via = t:poll(ignore)
	eq(e.exe, "B.exe"); eq(via, "game")
	t:set_game(nil)
	e, via = t:poll(ignore)
	eq(e.exe, "A.exe"); eq(via, "window")
end)

test("tracker: same game from both sources is not a change", function()
	local t = core.new_tracker()
	t:set_game("Hades.exe", "Hades")
	t:poll(ignore)
	t:set_windows({ { key = "W", exe = "hades.EXE" } })
	t:set_game(nil)
	local e, _, changed = t:poll(ignore)
	eq(e.exe, "hades.EXE"); eq(changed, false)
end)

test("tracker: ignored game capture hook falls through to window capture", function()
	local t = core.new_tracker()
	t:set_windows({ { key = "W", exe = "Game.exe" } })
	t:set_game("chrome.exe", "YouTube")
	local e, via = t:poll(ignore)
	eq(e.exe, "Game.exe"); eq(via, "window")
	t:set_windows({ { key = "Discord", exe = "Discord.exe" } })
	e = t:poll(ignore)
	eq(e, nil)
end)

test("tracker: first window found keeps priority", function()
	local t = core.new_tracker()
	t:set_windows({ { key = "A", exe = "A.exe" } })
	t:set_windows({ { key = "B", exe = "B.exe" }, { key = "A", exe = "A.exe" } })
	eq(t:poll(ignore).exe, "A.exe")
	t:set_windows({ { key = "B", exe = "B.exe" } })
	eq(t:poll(ignore).exe, "B.exe")
end)

test("tracker: reset_applied reports the same game again", function()
	local t = core.new_tracker()
	t:set_game("Hades.exe", "")
	t:poll(ignore)
	t:reset_applied()
	local _, _, changed = t:poll(ignore)
	eq(changed, true)
end)

test("tracker + machine: window detection records and stops after grace", function()
	local m, t = new(), core.new_tracker()
	local function step(now)
		local e, _, changed = t:poll(m.ignore)
		local out = {}
		if changed then
			if e then out = m:on_hook(e.exe, e.title, now) else m:on_unhook(now) end
		end
		for _, a in ipairs(m:on_tick(now)) do out[#out + 1] = a end
		return out
	end
	t:set_windows({ { key = "W", exe = "LOTF2-Win64-Shipping.exe", title = "LotF" } })
	eq(types(step(0)), "start")
	eq(obs_start(m, 0).game, "LOTF2-Win64-Shipping")
	eq(types(step(1)), "")
	t:set_windows({})
	eq(types(step(2)), "")
	eq(types(step(12)), "stop")
end)

---------------------------------------------------------------------------
-- Start/unhook race

test("game unhooking before OBS starts still stops the Desktop recording", function()
	local m = new()
	eq(types(m:on_hook("Hades.exe", "", 0)), "start")
	m:on_unhook(1)
	local info = obs_start(m, 2)
	eq(info.manual, false); eq(info.game, "Desktop")
	eq(types(m:on_tick(11)), "")
	eq(types(m:on_tick(12)), "stop")
end)

test("game unhooking before OBS starts and returning keeps recording", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0)
	m:on_unhook(1)
	m:on_hook("Hades.exe", "", 1)
	eq(obs_start(m, 2).game, "Hades")
	eq(types(m:on_tick(30)), "")
end)

---------------------------------------------------------------------------
-- Ignore lists

test("ignore_set merges OBS's list, Thresher's file and the fixed list", function()
	local set = core.ignore_set("Chrome.exe, vlc.exe", "# Thresher\nGame Launcher.EXE\n\n  Other.exe  \n")
	for _, exe in ipairs({ "chrome.exe", "vlc.exe", "game launcher.exe", "other.exe", "lockapp.exe", "snippingtool.exe" }) do
		eq(set[exe], true, exe)
	end
	eq(set["# thresher"], nil)
end)

test("ignore file: damaged or missing content adds nothing", function()
	eq(next(core.parse_ignore_file(nil)), nil)
	eq(next(core.parse_ignore_file("\0\255\254garbage\nC:\\Games\\Hades.exe\nnot an exe\n")), nil)
	eq(core.parse_ignore_file("ok.exe\n\0bad.exe")["ok.exe"], true)
end)

test("split_list keeps order and spelling, without duplicates", function()
	eq(table.concat(core.split_list("Discord.exe\nvlc.exe, discord.EXE\n\n"), "|"), "Discord.exe|vlc.exe")
end)

test("ignoring the app being auto-recorded stops at once", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	local a = m:configure({ ignore = core.parse_list("hades.exe") }, 5)
	eq(types(a), "stop")
	eq(m.hooked, nil)
	m:on_unhook(5) -- the tracker drops it on the next poll
	eq(types(m:on_tick(6)), "")
	eq(types(obs_stop(m, 7)), "sidecar")
end)

test("ignoring another app or during a manual recording stops nothing", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	eq(types(m:configure({ ignore = core.parse_list("other.exe") }, 5)), "")
	local m2 = new()
	m2:on_hook("Hades.exe", "", 0)
	m2.auto_requested = nil
	obs_start(m2, 0)
	eq(types(m2:configure({ ignore = core.parse_list("hades.exe") }, 5)), "")
end)

---------------------------------------------------------------------------
-- Picture

test("auto recording with no picture stops after the grace period", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	eq(types(m:on_picture(true, 1)), "")
	eq(types(m:on_picture(false, 2)), "")
	eq(types(m:on_picture(false, 11)), "")
	eq(types(m:on_picture(false, 12)), "stop")
	eq(types(m:on_picture(false, 13)), "", "only one stop")
	eq(obs_stop(m, 14)[1].data.game, "Hades")
end)

test("picture coming back (alt-tab, re-hook) keeps the auto recording", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	m:on_picture(false, 1)
	m:on_picture(true, 9)
	eq(types(m:on_picture(false, 10)), "")
	eq(types(m:on_picture(false, 19)), "")
	eq(types(m:on_picture(false, 20)), "stop")
end)

test("short grace still waits a few seconds for a picture", function()
	local m = new()
	m:configure({ grace = 0 })
	m:on_hook("Hades.exe", "", 0); obs_start(m, 0)
	eq(types(m:on_picture(false, 1)), "")
	eq(types(m:on_picture(false, 1 + core.MIN_PICTURE_WAIT - 1)), "")
	eq(types(m:on_picture(false, 1 + core.MIN_PICTURE_WAIT)), "stop")
end)

test("manual recording with no picture warns once and keeps recording", function()
	local m = new()
	obs_start(m, 0)
	eq(types(m:on_picture(false, 0)), "")
	eq(types(m:on_picture(false, core.MANUAL_WARN_AFTER - 1)), "")
	local a = m:on_picture(false, core.MANUAL_WARN_AFTER)
	eq(types(a), "warn")
	eq(types(m:on_picture(true, 100)), "")
	eq(types(m:on_picture(false, 101)), "")
	eq(types(m:on_picture(false, 500)), "", "once per recording")
	obs_stop(m, 501)
	obs_start(m, 600)
	m:on_picture(false, 600)
	eq(types(m:on_picture(false, 600 + core.MANUAL_WARN_AFTER)), "warn", "next recording warns again")
end)

test("no picture while not recording does nothing", function()
	local m = new()
	eq(types(m:on_picture(false, 0)), "")
	eq(types(m:on_picture(false, 1000)), "")
end)

---------------------------------------------------------------------------
-- Sidecar trigger and status file

test("sidecar records what started the recording", function()
	local m = new()
	m:on_hook("Hades.exe", "", 0, "window")
	obs_start(m, 0)
	eq(obs_stop(m, 5)[1].data.trigger, "window_capture")
	m:on_hook("Hades.exe", "", 10)
	obs_start(m, 10)
	eq(obs_stop(m, 15)[1].data.trigger, "game_capture")
	obs_start(m, 20)
	eq(obs_stop(m, 25)[1].data.trigger, "manual")
end)

test("status file lists the OBS script's own ignore entries", function()
	local text = core.status_json("0.4.0", { "Discord.exe", 'odd"name.exe' })
	eq(text, '{\n  "version": "0.4.0",\n  "ignored": ["Discord.exe", "odd\\"name.exe"],\n'
		.. '  "always_ignored": ["LockApp.exe", "SnippingTool.exe"],\n  "capture": null\n}\n')
	assert(core.status_json("1", {}):find('"ignored": %[%]'))
end)

test("status file reports what auto-detect couldn't capture", function()
	local text = core.status_json("1", {}, { state = "failed", game = "Odd \"Game\"", executable = "Odd.exe" })
	assert(text:find('"capture": { "state": "failed", "game": "Odd \\"Game\\"", "executable": "Odd.exe" }', 1, true), text)
end)

---------------------------------------------------------------------------
-- Auto-detect

test("encode_window_string is the inverse of parse_window_string", function()
	local s = core.encode_window_string("Lords of the Fallen II: Beta # 1", "Unreal:Window", "LOTF2-Win64-Shipping.exe")
	eq(s, "Lords of the Fallen II#3A Beta #22 1:Unreal#3AWindow:LOTF2-Win64-Shipping.exe")
	local w = core.parse_window_string(s)
	eq(w.title, "Lords of the Fallen II: Beta # 1"); eq(w.class, "Unreal:Window"); eq(w.exe, "LOTF2-Win64-Shipping.exe")
	eq(core.encode_window_string(nil, "", "a.exe"), "::a.exe")
	local odd = core.parse_window_string(core.encode_window_string("#3A#22", "", "x.exe"))
	eq(odd.title, "#3A#22", "escapes in the title survive")
end)

test("is_fullscreen: covers the monitor, not maximized with a title bar", function()
	local mon = { left = 0, top = 0, right = 2560, bottom = 1440 }
	local fs = core.is_fullscreen
	eq(fs({ left = 0, top = 0, right = 2560, bottom = 1440 }, mon), true)
	eq(fs({ left = -8, top = -8, right = 2568, bottom = 1448 }, mon, false, true, false), true, "borderless maximized")
	eq(fs({ left = -8, top = -8, right = 2568, bottom = 1448 }, mon, false, true, true), false, "maximized window")
	eq(fs({ left = -8, top = -8, right = 2568, bottom = 1400 }, mon), false, "taskbar visible")
	eq(fs({ left = 1, top = 0, right = 2558, bottom = 1440 }, mon), true, "2 px short still counts")
	eq(fs({ left = 0, top = 0, right = 2557, bottom = 1440 }, mon), false, "3 px short doesn't")
	eq(fs({ left = 0, top = 0, right = 2560, bottom = 1440 }, mon, true), false, "minimized")
	local second = { left = 2560, top = 0, right = 4480, bottom = 1080 }
	eq(fs({ left = 2560, top = 0, right = 4480, bottom = 1080 }, second), true, "second monitor")
	eq(fs({ left = 0, top = 0, right = 2560, bottom = 1440 }, second), false)
	eq(fs({ left = 0, top = 0, right = 0, bottom = 0 }, { left = 0, top = 0, right = 0, bottom = 0 }), false)
end)

local function fgwin(exe, pid, extra)
	local w = { pid = pid or 100, exe = exe, title = exe .. " title", class = "GameWindow", fullscreen = true }
	for k, v in pairs(extra or {}) do w[k] = v end
	return w
end

-- Runs auto-detect from t0 to t1 with the same input; returns all actions.
local function run_detect(d, input, t0, t1, ign)
	local out = {}
	for now = t0, t1 do
		for _, a in ipairs(d:step(input, now, ign or ignore, {})) do out[#out + 1] = a end
	end
	return out
end

test("autodetect: a fullscreen window nothing hooks gets the source after the wait", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("Odd.exe"), detected = false, picture = false, alive = true, target = "" }
	eq(types(run_detect(d, input, 0, core.HOOK_WAIT - 1)), "")
	local a = d:step(input, core.HOOK_WAIT, ignore, {})
	eq(types(a), "point")
	eq(a[1].exe, "Odd.exe"); eq(a[1].title, "Odd.exe title"); eq(a[1].class, "GameWindow")
	eq(d:status().state, "waiting"); eq(d:status().game, "Odd")
	eq(d:pointed_pid(), 100)
end)

test("autodetect: picture means capturing, no warning", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("Odd.exe"), alive = true, target = "" }
	run_detect(d, input, 0, core.HOOK_WAIT)
	input.target, input.picture, input.detected = "Odd.exe", true, true
	eq(types(run_detect(d, input, 16, 100)), "")
	eq(d:status().state, "capturing")
end)

test("autodetect: no picture warns once per game session", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("Odd.exe"), alive = true, target = "" }
	run_detect(d, input, 0, 15)
	input.target = "Odd.exe"
	eq(types(run_detect(d, input, 16, 15 + core.WINDOW_PICTURE_WAIT - 1)), "")
	local a = d:step(input, 15 + core.WINDOW_PICTURE_WAIT, ignore, {})
	eq(types(a), "failed"); eq(a[1].game, "Odd"); eq(a[1].exe, "Odd.exe")
	eq(d:status().state, "failed")
	-- Alt-tab and back, a resolution change: still the same session.
	eq(types(run_detect(d, { fg = fgwin("Odd.exe", 100, { fullscreen = false }), alive = true, target = "Odd.exe" }, 21, 30)), "")
	eq(types(run_detect(d, input, 31, 200)), "", "no second warning or re-point")
	-- The game closes: the session ends, but the source keeps the window.
	input.alive, input.fg = false, nil
	eq(types(run_detect(d, input, 201, 202)), "")
	eq(d:status(), nil)
	-- Next run of the game: a new session, warned again.
	input.alive, input.fg = true, fgwin("Odd.exe", 200)
	eq(types(run_detect(d, input, 300, 300 + core.HOOK_WAIT + core.WINDOW_PICTURE_WAIT)), "point,failed")
end)

test("autodetect: a late picture still counts", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("Odd.exe"), alive = true, target = "" }
	run_detect(d, input, 0, 30)
	eq(d:status().state, "failed")
	input.picture = true
	d:step(input, 31, ignore, {})
	eq(d:status().state, "capturing")
end)

test("autodetect: Game Capture hooking late clears the failure", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("Odd.exe"), alive = true, target = "Odd.exe" }
	run_detect(d, input, 0, 30)
	eq(d:status().state, "failed")
	input.detected = true
	eq(types(d:step(input, 31, ignore, {})), "")
	eq(d:status().state, "capturing")
end)

test("autodetect: the wait restarts on alt-tab, another window or a hook", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("Odd.exe"), alive = true, target = "" }
	run_detect(d, input, 0, 10)
	d:step({ fg = fgwin("Odd.exe", 100, { fullscreen = false }) }, 11, ignore, {})
	eq(types(run_detect(d, input, 12, 12 + core.HOOK_WAIT - 1)), "", "alt-tab restarts the wait")
	d:step({ fg = fgwin("Other.exe", 101) }, 30, ignore, {})
	eq(types(run_detect(d, input, 31, 31 + core.HOOK_WAIT - 1)), "", "another window restarts it")
	eq(types(run_detect(d, { fg = fgwin("Odd.exe"), detected = true }, 50, 100)), "", "Game Capture hooked it")
end)

test("autodetect: skips ignored apps, OBS's refused apps, the desktop and windows", function()
	local d = core.new_autodetect()
	local ign = core.ignore_set("Movies.exe", "Slides.exe")
	for _, fg in ipairs({
		fgwin("Movies.exe"), fgwin("slides.EXE"), fgwin("LockApp.exe"), fgwin("Taskmgr.exe"),
		fgwin("Battle.net.exe"), fgwin("obs64.exe"), fgwin("Odd.exe", 1, { class = "WorkerW" }),
		fgwin("Odd.exe", 1, { fullscreen = false }), fgwin("", 1), nil,
	}) do
		eq(types(run_detect(d, { fg = fg, alive = true, target = "" }, 0, 60, ign)), "", fg and fg.exe or "nil")
	end
end)

test("autodetect: ignoring the app the source points at clears it", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("Odd.exe"), alive = true, target = "" }
	run_detect(d, input, 0, 30)
	input.target = "Odd.exe"
	local ign = core.ignore_set("Odd.exe", nil)
	eq(types(d:step(input, 31, ign, {})), "clear")
	eq(d:status(), nil)
	-- A saved target from an earlier session is cleared too.
	local d2 = core.new_autodetect()
	eq(types(d2:step({ target = "odd.exe" }, 0, ign, {})), "clear")
end)

test("autodetect: a different fullscreen game takes over the source", function()
	local d = core.new_autodetect()
	run_detect(d, { fg = fgwin("Odd.exe"), alive = true, target = "" }, 0, 30)
	local a = run_detect(d, { fg = fgwin("Next.exe", 101), alive = true, target = "Odd.exe" }, 31, 31 + core.HOOK_WAIT)
	eq(types(a), "point"); eq(a[1].exe, "Next.exe")
	eq(d:pointed_pid(), 101)
end)

test("autodetect: the game name uses the mapping", function()
	local d = core.new_autodetect()
	local input = { fg = fgwin("C:\\Games\\RDR2.exe"), alive = true, target = "" }
	for now = 0, 20 do d:step(input, now, ignore, core.parse_mapping("RDR2.exe=Red Dead Redemption 2")) end
	eq(d:status().game, "Red Dead Redemption 2"); eq(d:status().executable, "RDR2.exe")
end)

test("sidecar trigger for auto-detect's Window Capture", function()
	local m = new()
	m:on_hook("Odd.exe", "", 0, "auto")
	obs_start(m, 0)
	eq(obs_stop(m, 5)[1].data.trigger, "auto_window_capture")
end)

print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
