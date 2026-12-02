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

local VERSION = "0.5.0"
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
local status_written = nil -- text of the status file we last wrote
local detect = core.new_autodetect()
local autodetect = true -- the "auto-detect" setting

-- The Window Capture source auto-detect aims at games Game Capture can't hook.
local AUTO_SOURCE = "Thresher Window Capture"
local WINDOW_METHOD_WGC = 2     -- "Windows 10 (1903 and up)"
local WINDOW_PRIORITY_EXE = 2   -- "Match title, otherwise find window of same executable"

-- Sources whose picture means something is being captured. Others (images,
-- text, colour) always have one.
local CAPTURE_IDS = { game_capture = true, window_capture = true, monitor_capture = true, dshow_input = true }

-- script_log reaches both the Script Log window and the OBS log (with the
-- script's name in front); blog only reaches the OBS log.
local function write_log(level, text)
	if obs.script_log then
		obs.script_log(level, text)
	else
		obs.blog(level, text)
	end
end

local function log(fmt, ...)
	write_log(obs.LOG_INFO, string.format(fmt, ...))
end

local function warn(fmt, ...)
	write_log(obs.LOG_WARNING, string.format(fmt, ...))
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

-- Tells Thresher which apps this script's own settings ignore, and which
-- game auto-detect couldn't capture. Only written when Thresher is
-- installed, so script-only users get no new folder. Skipped when nothing
-- changed.
local function write_status(force)
	local dir = shared_dir
	if not dir or not (obs.os_file_exists and obs.os_file_exists(dir)) then return end
	local text = core.status_json(VERSION, core.split_list(obs_ignore_text), detect:status())
	if text == status_written and not force then return end
	if write_file(dir .. "/obs-script-status.json", text) then
		status_written = text
	else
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
		int WideCharToMultiByte(uint32_t codepage, uint32_t flags, const uint16_t *w, int n, char *out, int out_n,
			const char *default_char, int *used_default);

		typedef struct { int32_t left, top, right, bottom; } thresher_rect;
		typedef struct {
			uint32_t cbSize; thresher_rect rcMonitor; thresher_rect rcWork; uint32_t dwFlags;
		} thresher_monitorinfo;
		void *GetForegroundWindow(void);
		int GetWindowRect(void *hwnd, thresher_rect *rect);
		void *MonitorFromWindow(void *hwnd, uint32_t flags);
		int GetMonitorInfoW(void *monitor, thresher_monitorinfo *info);
		int32_t GetWindowLongW(void *hwnd, int index);
		int IsIconic(void *hwnd);
		int IsZoomed(void *hwnd);
		int GetWindowTextW(void *hwnd, uint16_t *text, int max);
		int GetClassNameW(void *hwnd, uint16_t *name, int max);
		uint32_t GetWindowThreadProcessId(void *hwnd, uint32_t *pid);
		uint32_t GetCurrentProcessId(void);
		void *OpenProcess(uint32_t access, int inherit, uint32_t pid);
		int QueryFullProcessImageNameW(void *process, uint32_t flags, uint16_t *name, uint32_t *size);
		int GetExitCodeProcess(void *process, uint32_t *code);
		int CloseHandle(void *handle);
	]])
	if not ok then return win end
	local ok_shell, shell32 = pcall(ffi.load, "shell32")
	local ok_bit, bit = pcall(require, "bit")
	if not ok_shell or not ok_bit then return win end
	win = { ffi = ffi, C = ffi.C, shell32 = shell32, bit = bit }
	return win
end

-- UTF-8 from n WCHARs.
local function utf8(w, wide, n)
	if n <= 0 then return "" end
	local size = w.C.WideCharToMultiByte(65001, 0, wide, n, nil, 0, nil, nil)
	if size <= 0 then return "" end
	local buf = w.ffi.new("char[?]", size)
	w.C.WideCharToMultiByte(65001, 0, wide, n, buf, size, nil, nil)
	return w.ffi.string(buf, size)
end

local PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
local STILL_ACTIVE = 259
local GWL_STYLE = -16
local WS_CAPTION = 0x00C00000
local MONITOR_DEFAULTTONEAREST = 2

-- Full path of a process's executable, or nil.
local function process_exe(w, pid)
	local h = w.C.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
	if h == nil then return nil end
	local buf = w.ffi.new("uint16_t[1024]")
	local size = w.ffi.new("uint32_t[1]", 1024)
	local path = nil
	if w.C.QueryFullProcessImageNameW(h, 0, buf, size) ~= 0 then path = utf8(w, buf, size[0]) end
	w.C.CloseHandle(h)
	return path
end

local function process_alive(pid)
	local w = load_win()
	if not w or not pid then return false end
	local ok, alive = pcall(function()
		local h = w.C.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
		if h == nil then return false end
		local code = w.ffi.new("uint32_t[1]")
		local running = w.C.GetExitCodeProcess(h, code) ~= 0 and code[0] == STILL_ACTIVE
		w.C.CloseHandle(h)
		return running
	end)
	return ok and alive
end

local function rect(r)
	return { left = r.left, top = r.top, right = r.right, bottom = r.bottom }
end

local foreground_failed = false -- logged once

-- The foreground window as auto-detect sees it: { pid, fullscreen, exe,
-- title, class }, with exe, title and class only for fullscreen windows.
-- nil when there is none, it's OBS's own, or ffi isn't usable.
local function foreground()
	local w = load_win()
	if not w then return nil end
	local ok, fg = pcall(function()
		local ffi, C = w.ffi, w.C
		local hwnd = C.GetForegroundWindow()
		if hwnd == nil then return nil end
		local pid = ffi.new("uint32_t[1]")
		C.GetWindowThreadProcessId(hwnd, pid)
		if pid[0] == 0 or pid[0] == C.GetCurrentProcessId() then return nil end
		local r = ffi.new("thresher_rect")
		local mi = ffi.new("thresher_monitorinfo")
		mi.cbSize = ffi.sizeof(mi)
		if C.GetWindowRect(hwnd, r) == 0
			or C.GetMonitorInfoW(C.MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), mi) == 0 then
			return nil
		end
		local caption = w.bit.band(C.GetWindowLongW(hwnd, GWL_STYLE), WS_CAPTION) == WS_CAPTION
		local fg = { pid = pid[0] }
		fg.fullscreen = core.is_fullscreen(rect(r), rect(mi.rcMonitor),
			C.IsIconic(hwnd) ~= 0, C.IsZoomed(hwnd) ~= 0, caption)
		if not fg.fullscreen then return fg end
		local text = ffi.new("uint16_t[512]")
		fg.title = utf8(w, text, C.GetWindowTextW(hwnd, text, 512))
		fg.class = utf8(w, text, C.GetClassNameW(hwnd, text, 512))
		fg.exe = core.basename(process_exe(w, pid[0]) or "")
		return fg
	end)
	if not ok then
		if not foreground_failed then
			foreground_failed = true
			warn("couldn't read the foreground window: %s", tostring(fg))
		end
		return nil
	end
	return fg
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
		if via == "window" and e.key == AUTO_SOURCE then via = "auto" end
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
-- Auto-detect's own source counts while auto-detect is on, even when the
-- user's Window Capture sources don't.
local function poll_windows()
	local seen = {}
	if watch_windows or autodetect then
		local sources = obs.obs_enum_sources()
		if sources then
			for _, s in ipairs(sources) do
				local name = obs.obs_source_get_name(s)
				local wanted = (name == AUTO_SOURCE and autodetect) or (name ~= AUTO_SOURCE and watch_windows)
				if wanted and obs.obs_source_get_unversioned_id(s) == "window_capture"
					and obs.obs_source_showing(s)
					and obs.obs_source_get_width(s) > 0 then
					local st = obs.obs_source_get_settings(s)
					local w = core.parse_window_string(obs.obs_data_get_string(st, "window"))
					obs.obs_data_release(st)
					if w then
						seen[#seen + 1] = { key = name, exe = w.exe, title = w.title }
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

---------------------------------------------------------------------------
-- Auto-detect's Window Capture source
---------------------------------------------------------------------------

-- Our source, or nil when it doesn't exist or the name is taken by another
-- kind (then the second value is true). The caller releases it.
local function get_auto_source()
	local src = obs.obs_get_source_by_name(AUTO_SOURCE)
	if src and obs.obs_source_get_unversioned_id(src) ~= "window_capture" then
		obs.obs_source_release(src)
		return nil, true
	end
	return src, false
end

-- The executable our source points at ("" for none), and whether it has a
-- picture on the program output.
local function auto_source_state()
	local src = get_auto_source()
	if not src then return "", false end
	local st = obs.obs_source_get_settings(src)
	local w = core.parse_window_string(obs.obs_data_get_string(st, "window"))
	obs.obs_data_release(st)
	local picture = obs.obs_source_active(src) and obs.obs_source_get_width(src) > 0
	obs.obs_source_release(src)
	return w and w.exe or "", picture
end

-- Scales an item to fit the canvas, so a game at another resolution still fills it.
local function fit_to_canvas(item)
	local ovi = obs.obs_video_info()
	if not obs.obs_get_video_info(ovi) then return end
	local size = obs.vec2()
	size.x, size.y = ovi.base_width, ovi.base_height
	obs.obs_sceneitem_set_bounds_type(item, obs.OBS_BOUNDS_SCALE_INNER)
	obs.obs_sceneitem_set_bounds_alignment(item, 0) -- centred
	obs.obs_sceneitem_set_bounds(item, size)
end

-- Puts our source in the scene being recorded, unless it's already there,
-- just below the Game Capture source so a hooked game stays on top. Other
-- items are left as they are.
local function add_to_scene(src)
	local scene_src = obs.obs_frontend_get_current_scene()
	if not scene_src then return end
	local scene = obs.obs_scene_from_source(scene_src)
	if scene and not obs.obs_scene_find_source_recursive(scene, AUTO_SOURCE) then
		local item = obs.obs_scene_add(scene, src)
		if item then
			fit_to_canvas(item)
			local gc = attached_name and obs.obs_scene_find_source(scene, attached_name)
			if gc then
				obs.obs_sceneitem_set_order_position(item, obs.obs_sceneitem_get_order_position(gc))
			end
			log("added '%s' to scene '%s'", AUTO_SOURCE, obs.obs_source_get_name(scene_src))
		end
	end
	obs.obs_source_release(scene_src)
end

-- Aims our source at a window, creating it the first time.
local function point_auto_source(exe, title, class)
	local st = obs.obs_data_create()
	obs.obs_data_set_string(st, "window", core.encode_window_string(title, class, exe))
	obs.obs_data_set_int(st, "method", WINDOW_METHOD_WGC)
	obs.obs_data_set_int(st, "priority", WINDOW_PRIORITY_EXE)
	local src, taken = get_auto_source()
	if src then
		obs.obs_source_update(src, st)
	elseif taken then
		warn("another kind of source is called '%s'; rename it so auto-detect can use the name", AUTO_SOURCE)
	else
		src = obs.obs_source_create("window_capture", AUTO_SOURCE, st, nil)
	end
	obs.obs_data_release(st)
	if not src then return end
	add_to_scene(src)
	obs.obs_source_release(src)
end

local function clear_auto_source()
	local src = get_auto_source()
	if not src then return end
	local st = obs.obs_data_create()
	obs.obs_data_set_string(st, "window", "")
	obs.obs_source_update(src, st)
	obs.obs_data_release(st)
	obs.obs_source_release(src)
	log("'%s' no longer captures an ignored app", AUTO_SOURCE)
end

local function run_detect(actions)
	for _, a in ipairs(actions) do
		if a.type == "point" then
			log("Game Capture hasn't hooked fullscreen %s (%s) for %d s; pointing '%s' at it",
				a.exe, a.title, core.HOOK_WAIT, AUTO_SOURCE)
			point_auto_source(a.exe, a.title, a.class)
		elseif a.type == "clear" then
			clear_auto_source()
		elseif a.type == "failed" then
			warn("can't capture %s (%s): Game Capture didn't hook it and '%s' has no picture. "
				.. "Open '%s' in OBS, make sure it's visible in the scene you record, and pick the game's window. "
				.. "If the game runs as administrator, run OBS as administrator too.",
				a.game, a.exe, AUTO_SOURCE, AUTO_SOURCE)
			notify("Thresher can't capture " .. a.game,
				"Game Capture didn't hook it and Window Capture shows nothing. In OBS, open the '"
				.. AUTO_SOURCE .. "' source and pick the game's window. Thresher's help has more steps.")
		end
	end
end

-- Runs auto-detect once a second.
local function autodetect_tick(now)
	local target, picture = auto_source_state()
	local input = { target = target, picture = picture }
	if autodetect then
		input.detected = tracker:effective(machine.ignore) ~= nil
		input.fg = foreground()
		input.alive = process_alive(detect:pointed_pid())
	end
	run_detect(detect:step(input, now, machine.ignore, machine.mapping))
	write_status()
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
	autodetect_tick(now)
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
	autodetect = obs.obs_data_get_bool(settings, "autodetect")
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
games Game Capture can't hook (anti-cheat). A fullscreen game nothing hooks for 15 s is
captured through a "Thresher Window Capture" source the script adds. Manual recordings still work
(named after the hooked game, or "Desktop").<br>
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
	obs.obs_properties_add_bool(props, "autodetect",
		"Auto-detect fullscreen games Game Capture can't hook (uses a '" .. AUTO_SOURCE .. "' source)")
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
	obs.obs_data_set_default_bool(settings, "autodetect", true)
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
	if not load_win() then warn("LuaJIT ffi isn't usable: no notifications and no auto-detect") end
	log("loaded v%s", VERSION)
end

function script_unload()
	obs.timer_remove(tick)
	-- Nothing is being watched any more, so don't leave a warning for Thresher.
	detect = core.new_autodetect()
	write_status()
	remove_tray()
	restore_format()
	detach()
end
