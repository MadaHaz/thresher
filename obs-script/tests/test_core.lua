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

print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
