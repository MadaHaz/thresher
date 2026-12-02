-- Copyright (c) 2026 MadaHaz. MIT License, see the LICENSE file.
-- Thresher auto-record for OBS Studio.
-- Starts recording when a Game Capture source hooks a game (or a Window
-- Capture source finds its window), stops after the game closes, names files after the game and writes a JSON sidecar.
-- Stops automatic recordings that capture nothing and warns about manual ones.
--
-- Install: Tools -> Scripts -> "+" -> pick this file. Keep thresher_core.lua
-- in the same folder.

local obs = obslua
local core = dofile(script_path() .. "thresher_core.lua")

local VERSION = "0.4.0"
local DEFAULT_MAPPING = [[
# One per line: executable=Game name
# Overwatch.exe=Overwatch
# FortniteClient-Win64-Shipping.exe=Fortnite
]]

local settings_ref = nil
local machine = nil
local source_name = ""
local subfolders = true
local watch_windows = true
local tracker = core.new_tracker()
local attached_name = nil -- name of the Game Capture source we watch

local attached_weak = nil -- weak ref to the source whose signals we're connected to
local saved_format = nil  -- user's FilenameFormatting while ours is applied
local tick_count = 0
local obs_ignore_text = "" -- the ignore list typed in these settings
local file_ignore_text = nil -- Thresher's ignored-apps.txt, or nil when missing
local shared_dir = nil -- %APPDATA%\Thresher, found at load

-- Sources whose picture means something is being captured. Others (images,
-- text, colour) always have one.
local CAPTURE_IDS = { game_capture = true, window_capture = true, monitor_capture = true, dshow_input = true }

local function log(fmt, ...)
	obs.blog(obs.LOG_INFO, string.format(fmt, ...))
end

local function warn(fmt, ...)
	obs.blog(obs.LOG_WARNING, string.format(fmt, ...))
end

---------------------------------------------------------------------------
-- Files shared with the Thresher app (%APPDATA%\Thresher)
---------------------------------------------------------------------------

local function thresher_dir()
	-- UTF-8 even when the user name isn't ASCII, unlike os.getenv.
	local ok, dir = pcall(function() return obs.os_get_config_path_ptr("Thresher") end)
	if ok and type(dir) == "string" and dir ~= "" then return dir end
	local appdata = os.getenv("APPDATA")
	return appdata and (appdata .. "\\Thresher") or nil
end

local function read_file(path)
	if obs.os_quick_read_utf8_file then
		return obs.os_quick_read_utf8_file(path)
	end
	local f = io.open(path, "rb")
	if not f then return nil end
	local text = f:read("*a")
	f:close()
	return text
end

local function write_file(path, text)
	if obs.os_quick_write_utf8_file then
		return obs.os_quick_write_utf8_file(path, text, #text, false)
	end
	local f = io.open(path, "wb")
	if not f then return false end
	f:write(text)
	f:close()
	return true
end

-- Tells Thresher which apps this script's own settings ignore. Only written
-- when Thresher is installed, so script-only users get no new folder.
local function write_status()
	local dir = shared_dir
	if not dir or not (obs.os_file_exists and obs.os_file_exists(dir)) then return end
	local text = core.status_json(VERSION, core.split_list(obs_ignore_text))
	if not write_file(dir .. "/obs-script-status.json", text) then
		warn("couldn't write %s/obs-script-status.json", dir)
	end
end

---------------------------------------------------------------------------
-- Windows notification and sound, through LuaJIT's ffi. Everything is
-- optional: without ffi the warning only goes to the script log.
---------------------------------------------------------------------------

local win = nil -- table of helpers, or false when ffi isn't usable
local tray = nil -- { hwnd } while our notification icon exists

local NIM_ADD, NIM_MODIFY, NIM_DELETE = 0, 1, 2
local NIF_ICON, NIF_TIP, NIF_INFO = 0x2, 0x4, 0x10
local NIIF_WARNING = 0x2
local NIIF_NOSOUND = 0x10 -- our own sound plays instead, even when Windows holds the notification back
local IDI_WARNING = 32515
local MB_ICONWARNING = 0x30
local TRAY_ID = 0x5448
local TRAY_SECONDS = 30

local function load_win()
	if win ~= nil then return win end
	win = false
	local ok, ffi = pcall(require, "ffi")
	if not ok or ffi.os ~= "Windows" then return win end
	ok = pcall(ffi.cdef, [[
		typedef struct {
			uint32_t Data1; uint16_t Data2; uint16_t Data3; uint8_t Data4[8];
		} thresher_guid;
		typedef struct {
			uint32_t cbSize; void *hWnd; uint32_t uID; uint32_t uFlags;
			uint32_t uCallbackMessage; void *hIcon; uint16_t szTip[128];
			uint32_t dwState; uint32_t dwStateMask; uint16_t szInfo[256];
			uint32_t uVersion; uint16_t szInfoTitle[64]; uint32_t dwInfoFlags;
			thresher_guid guidItem; void *hBalloonIcon;
		} thresher_notifyicondata;
		int Shell_NotifyIconW(uint32_t message, thresher_notifyicondata *data);
		int MessageBeep(uint32_t type);
		void *LoadIconW(void *instance, uintptr_t name);
		void *CreateWindowExW(uint32_t ex_style, const uint16_t *cls, const uint16_t *name,
			uint32_t style, int x, int y, int w, int h, void *parent, void *menu, void *instance, void *param);
		int DestroyWindow(void *hwnd);
		int MultiByteToWideChar(uint32_t codepage, uint32_t flags, const char *s, int n, uint16_t *out, int out_n);
	]])
	if not ok then return win end
	local ok_shell, shell32 = pcall(ffi.load, "shell32")
	if not ok_shell then return win end
	win = { ffi = ffi, C = ffi.C, shell32 = shell32 }
	return win
end

-- Copies UTF-8 text into a fixed WCHAR array, cut to fit.
local function wcopy(w, dst, size, text)
	local n = #text + 1
	local buf = w.ffi.new("uint16_t[?]", n)
	local len = w.C.MultiByteToWideChar(65001, 0, text, -1, buf, n)
	if len <= 0 then return end
	len = math.min(len - 1, size - 1)
	w.ffi.copy(dst, buf, len * 2)
	dst[len] = 0
end

local function tray_data(w)
	local d = w.ffi.new("thresher_notifyicondata")
	d.cbSize = w.ffi.sizeof(d)
	d.hWnd = tray.hwnd
	d.uID = TRAY_ID
	return d
end

local function remove_tray()
	obs.timer_remove(remove_tray)
	if not tray or not win then return end
	pcall(function()
		win.shell32.Shell_NotifyIconW(NIM_DELETE, tray_data(win))
		win.C.DestroyWindow(tray.hwnd)
	end)
	tray = nil
end

-- Plays the warning sound and shows a Windows notification.
local function notify(title, text)
	local w = load_win()
	if not w then return end
	local ok, err = pcall(function()
		w.C.MessageBeep(MB_ICONWARNING)
		local message = NIM_MODIFY
		if not tray then
			-- A message-only window of our own owns the icon, so nothing of OBS's is touched.
			local static = w.ffi.new("uint16_t[7]", { 83, 84, 65, 84, 73, 67, 0 }) -- "STATIC"
			local hwnd = w.C.CreateWindowExW(0, static, nil, 0, 0, 0, 0, 0,
				w.ffi.cast("void *", -3), nil, nil, nil)
			if hwnd == nil then error("CreateWindowExW failed") end
			tray = { hwnd = hwnd }
			message = NIM_ADD
		end
		local d = tray_data(w)
		d.uFlags = NIF_ICON + NIF_TIP + NIF_INFO
		d.hIcon = w.C.LoadIconW(nil, IDI_WARNING)
		d.dwInfoFlags = NIIF_WARNING + NIIF_NOSOUND
		wcopy(w, d.szTip, 128, "Thresher")
		wcopy(w, d.szInfoTitle, 64, title)
		wcopy(w, d.szInfo, 256, text)
		if w.shell32.Shell_NotifyIconW(message, d) == 0 then error("Shell_NotifyIconW failed") end
		obs.timer_remove(remove_tray)
		obs.timer_add(remove_tray, TRAY_SECONDS * 1000)
	end)
	if not ok then warn("notification failed: %s", tostring(err)) end
end

---------------------------------------------------------------------------
-- Profile filename format
---------------------------------------------------------------------------

local function apply_format(fmt)
	local cfg = obs.obs_frontend_get_profile_config()
	if saved_format == nil then
		saved_format = obs.config_get_string(cfg, "Output", "FilenameFormatting") or ""
	end
	obs.config_set_string(cfg, "Output", "FilenameFormatting", fmt)
end

local function restore_format()
	if saved_format == nil then return end
	local cfg = obs.obs_frontend_get_profile_config()
	obs.config_set_string(cfg, "Output", "FilenameFormatting", saved_format)
	saved_format = nil
end

---------------------------------------------------------------------------
-- Actions from the state machine
---------------------------------------------------------------------------

local function write_sidecar(data)
	local video = obs.obs_frontend_get_last_recording()
	local path = core.sidecar_path(video)
	if not path then
		warn("no recording path; sidecar not written")
		return
	end
	data.thresher_version = VERSION
	local text = core.json_encode(data, core.SIDECAR_KEYS)
	local ok = false
	if obs.os_quick_write_utf8_file then
		ok = obs.os_quick_write_utf8_file(path, text, #text, false)
	else
		local f = io.open(path, "wb")
		if f then
			f:write(text)
			f:close()
			ok = true
		end
	end
	if ok then
		log("sidecar written: %s", path)
	else
		warn("failed to write sidecar: %s", path)
	end
end

local function run(actions)
	for _, a in ipairs(actions) do
		if a.type == "start" then
			log("starting recording")
			obs.obs_frontend_recording_start()
		elseif a.type == "stop" then
			log("stopping recording")
			obs.obs_frontend_recording_stop()
		elseif a.type == "sidecar" then
			write_sidecar(a.data)
		elseif a.type == "warn" then
			warn("recording '%s' but no capture source has a picture", a.game)
			notify("Thresher: nothing is being captured",
				"OBS is recording '" .. a.game .. "', but no capture source has a picture. "
				.. "The recording continues; stop it if you didn't mean to start it.")
		end
	end
end

---------------------------------------------------------------------------
-- Game Capture signals
---------------------------------------------------------------------------

-- Feeds the tracker's verdict to the state machine when it changes.
local function reconcile()
	local e, via, changed = tracker:poll(machine.ignore)
	if not changed then return end
	local now = os.time()
	if e then
		local actions, why = machine:on_hook(e.exe, e.title, now, via)
		log("hooked %s (%s) via %s '%s' -> %s", e.exe, e.title,
			via == "game" and "Game Capture" or "Window Capture", e.key, why)
		run(actions)
	else
		local _, why = machine:on_unhook(now)
		if why == "grace" then
			log("unhooked; stopping in %d s unless the game returns", machine.grace)
		else
			log("unhooked")
		end
	end
end

local function on_hooked(cd)
	local exe = obs.calldata_string(cd, "executable") or ""
	local title = obs.calldata_string(cd, "title") or ""
	tracker:set_game(exe, title, attached_name)
	-- A fresh hook of the same game still counts (e.g. after a manual stop).
	tracker:reset_applied()
	reconcile()
end

local function on_unhooked(cd)
	tracker:set_game(nil)
	reconcile()
end

-- Window Capture has no hooked signal, so poll: a source counts when it is
-- shown in a scene and has a picture (width is 0 while its window is missing).
local function poll_windows()
	local seen = {}
	if watch_windows then
		local sources = obs.obs_enum_sources()
		if sources then
			for _, s in ipairs(sources) do
				if obs.obs_source_get_unversioned_id(s) == "window_capture"
					and obs.obs_source_showing(s)
					and obs.obs_source_get_width(s) > 0 then
					local st = obs.obs_source_get_settings(s)
					local w = core.parse_window_string(obs.obs_data_get_string(st, "window"))
					obs.obs_data_release(st)
					if w then
						seen[#seen + 1] = { key = obs.obs_source_get_name(s), exe = w.exe, title = w.title }
					end
				end
			end
			obs.source_list_release(sources)
		end
	end
	tracker:set_windows(seen)
end

-- Whether any capture source on the program output has a picture. A hooked
-- game counts even while its scene is dark.
local function has_picture()
	local found = false
	local sources = obs.obs_enum_sources()
	if sources then
		for _, s in ipairs(sources) do
			if CAPTURE_IDS[obs.obs_source_get_unversioned_id(s)]
				and obs.obs_source_active(s)
				and obs.obs_source_get_width(s) > 0 then
				found = true
				break
			end
		end
		obs.source_list_release(sources)
	end
	return found
end

local function detach()
	if not attached_weak then return end
	local src = obs.obs_weak_source_get_source(attached_weak)
	if src then
		local sh = obs.obs_source_get_signal_handler(src)
		obs.signal_handler_disconnect(sh, "hooked", on_hooked)
		obs.signal_handler_disconnect(sh, "unhooked", on_unhooked)
		obs.obs_source_release(src)
	end
	obs.obs_weak_source_release(attached_weak)
	attached_weak = nil
	attached_name = nil
	tracker:set_game(nil)
end

-- Asks the source whether it is already hooked (e.g. game running before
-- OBS finished loading or the script was reloaded).
local function check_already_hooked(src)
	if not obs.calldata_create then return end
	local cd = obs.calldata_create()
	local ph = obs.obs_source_get_proc_handler(src)
	if obs.proc_handler_call(ph, "get_hooked", cd) and obs.calldata_bool(cd, "hooked") then
		on_hooked(cd)
	end
	obs.calldata_destroy(cd)
end

-- First game_capture source, used when none is chosen in settings.
local function first_game_capture_name()
	local name = nil
	local sources = obs.obs_enum_sources()
	if sources then
		for _, s in ipairs(sources) do
			if obs.obs_source_get_unversioned_id(s) == "game_capture" then
				name = obs.obs_source_get_name(s)
				break
			end
		end
		obs.source_list_release(sources)
	end
	return name
end

-- (Re)connects to the chosen source if it isn't already connected.
local function attach()
	local name = source_name ~= "" and source_name or first_game_capture_name()
	if not name then
		if attached_weak then detach() end
		return
	end
	local src = obs.obs_get_source_by_name(name)
	if not src then
		if attached_weak then
			log("source '%s' is gone; detached", name)
			detach()
		end
		return
	end
	if attached_weak and obs.obs_weak_source_references_source(attached_weak, src) then
		obs.obs_source_release(src)
		return
	end
	detach()
	if obs.obs_source_get_unversioned_id(src) ~= "game_capture" then
		warn("source '%s' is not a Game Capture source", name)
		obs.obs_source_release(src)
		return
	end
	local sh = obs.obs_source_get_signal_handler(src)
	obs.signal_handler_connect(sh, "hooked", on_hooked)
	obs.signal_handler_connect(sh, "unhooked", on_unhooked)
	attached_weak = obs.obs_source_get_weak_source(src)
	attached_name = name
	log("watching Game Capture source '%s'", name)
	check_already_hooked(src)
	obs.obs_source_release(src)
end

---------------------------------------------------------------------------
-- Frontend events
---------------------------------------------------------------------------

local function on_event(event)
	local now = os.time()
	if event == obs.OBS_FRONTEND_EVENT_RECORDING_STARTING then
		local info = machine:on_recording_starting(now)
		apply_format(core.filename_format(info.game, subfolders))
		log("recording '%s' (%s)", info.game, info.manual and "manual" or "auto")
	elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STARTED then
		-- The path is generated by now; put the user's format back.
		restore_format()
		if not machine.recording then machine:adopt_recording(now) end
	elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPING then
		machine:on_recording_stopping()
	elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPED then
		restore_format()
		log("recording stopped")
		run(machine:on_recording_stopped(now, obs.obs_get_version_string()))
	elseif event == obs.OBS_FRONTEND_EVENT_FINISHED_LOADING
		or event == obs.OBS_FRONTEND_EVENT_SCENE_COLLECTION_CHANGED
		or event == obs.OBS_FRONTEND_EVENT_SCENE_CHANGED then
		attach()
	elseif event == obs.OBS_FRONTEND_EVENT_EXIT then
		-- STOPPED may arrive after scripts unload, so write the sidecar now.
		if obs.obs_frontend_recording_active() then
			log("OBS exiting; stopping recording")
			local cur = machine.current
			if cur and not cur.adopted then
				machine.start_after_stop = false
				run(machine:on_recording_stopped(now, obs.obs_get_version_string()))
			end
			obs.obs_frontend_recording_stop()
		end
		restore_format()
		detach()
	end
end

-- Rebuilds the ignore set from both lists. An auto recording of an app that
-- is now ignored stops.
local function apply_ignore()
	run(machine:configure({ ignore = core.ignore_set(obs_ignore_text, file_ignore_text) }, os.time()))
	-- Re-evaluate on the next tick.
	tracker:reset_applied()
end

-- Picks up changes Thresher made to its list. A missing file counts as empty.
local function check_ignore_file()
	local text = shared_dir and read_file(shared_dir .. "/ignored-apps.txt") or nil
	if text ~= file_ignore_text then
		file_ignore_text = text
		log("Thresher's ignore list %s", text and "changed" or "is missing")
		apply_ignore()
	end
end

local function tick()
	poll_windows()
	reconcile()
	local now = os.time()
	run(machine:on_tick(now))
	run(machine:on_picture(has_picture(), now))
	tick_count = tick_count + 1
	if tick_count % 5 == 0 then
		attach()
		check_ignore_file()
	end
end

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local function read_settings(settings)
	source_name = obs.obs_data_get_string(settings, "source")
	subfolders = obs.obs_data_get_bool(settings, "subfolders")
	watch_windows = obs.obs_data_get_bool(settings, "watch_windows")
	obs_ignore_text = obs.obs_data_get_string(settings, "ignore")
	local opts = {
		enabled = obs.obs_data_get_bool(settings, "enabled"),
		grace = obs.obs_data_get_int(settings, "grace"),
		mapping = core.parse_mapping(obs.obs_data_get_string(settings, "mapping")),
	}
	if machine then
		machine:configure(opts)
	else
		machine = core.new_machine(opts)
	end
	apply_ignore()
	write_status()
end

local function fill_source_list(list)
	obs.obs_property_list_clear(list)
	obs.obs_property_list_add_string(list, "(first Game Capture source)", "")
	local sources = obs.obs_enum_sources()
	if sources then
		for _, s in ipairs(sources) do
			if obs.obs_source_get_unversioned_id(s) == "game_capture" then
				local n = obs.obs_source_get_name(s)
				obs.obs_property_list_add_string(list, n, n)
			end
		end
		obs.source_list_release(sources)
	end
end

function script_description()
	return [[<b>Thresher auto-record</b> v]] .. VERSION .. [[<br>
Records automatically while a game is hooked by Game Capture and names each
file after the game. Window Capture sources shown in a scene count too, for
games Game Capture can't hook (anti-cheat). Manual recordings still work (named after the hooked
game, or "Desktop").<br>
Apps ignored in Thresher's Settings are skipped too, as well as the ones listed here.]]
end

function script_properties()
	local props = obs.obs_properties_create()
	obs.obs_properties_add_bool(props, "enabled", "Auto-record enabled")
	local list = obs.obs_properties_add_list(props, "source", "Game Capture source",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_STRING)
	fill_source_list(list)
	obs.obs_properties_add_button(props, "refresh", "Refresh source list", function(p, _)
		fill_source_list(obs.obs_properties_get(p, "source"))
		return true
	end)
	obs.obs_properties_add_bool(props, "watch_windows", "Also record when a Window Capture source finds its window")
	obs.obs_properties_add_int(props, "grace", "Stop delay after game closes (s)", 0, 300, 1)
	obs.obs_properties_add_bool(props, "subfolders", "Per-game subfolders")
	obs.obs_properties_add_text(props, "ignore", "Ignored executables (one per line)", obs.OBS_TEXT_MULTILINE)
	obs.obs_properties_add_text(props, "mapping", "Name mapping (exe=Name, one per line)", obs.OBS_TEXT_MULTILINE)
	return props
end

function script_defaults(settings)
	obs.obs_data_set_default_bool(settings, "enabled", true)
	obs.obs_data_set_default_string(settings, "source", "")
	obs.obs_data_set_default_int(settings, "grace", 10)
	obs.obs_data_set_default_bool(settings, "subfolders", true)
	obs.obs_data_set_default_bool(settings, "watch_windows", true)
	obs.obs_data_set_default_string(settings, "ignore", table.concat(core.DEFAULT_IGNORE, "\n"))
	obs.obs_data_set_default_string(settings, "mapping", DEFAULT_MAPPING)
end

function script_update(settings)
	read_settings(settings)
	if settings_ref then attach() end
end

function script_load(settings)
	settings_ref = settings
	shared_dir = thresher_dir()
	file_ignore_text = shared_dir and read_file(shared_dir .. "/ignored-apps.txt") or nil
	read_settings(settings)
	obs.obs_frontend_add_event_callback(on_event)
	obs.timer_add(tick, 1000)
	if obs.obs_frontend_recording_active() then
		machine:adopt_recording(os.time())
	end
	-- On OBS startup sources don't exist yet; FINISHED_LOADING attaches later.
	attach()
	log("loaded v%s", VERSION)
end

function script_unload()
	obs.timer_remove(tick)
	remove_tray()
	restore_format()
	detach()
end
