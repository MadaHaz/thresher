-- Copyright (c) 2026 MadaHaz. MIT License, see the LICENSE file.
-- Thresher auto-record for OBS Studio.
-- Starts recording when a Game Capture source hooks a game (or a Window
-- Capture source finds its window), stops after the game closes, names files after the game and writes a JSON sidecar.
--
-- Install: Tools -> Scripts -> "+" -> pick this file. Keep thresher_core.lua
-- in the same folder.

local obs = obslua
local core = dofile(script_path() .. "thresher_core.lua")

local VERSION = "0.3.0"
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

local function log(fmt, ...)
	obs.blog(obs.LOG_INFO, string.format(fmt, ...))
end

local function warn(fmt, ...)
	obs.blog(obs.LOG_WARNING, string.format(fmt, ...))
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
		local actions, why = machine:on_hook(e.exe, e.title, now)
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

local function tick()
	poll_windows()
	reconcile()
	run(machine:on_tick(os.time()))
	tick_count = tick_count + 1
	if tick_count % 5 == 0 then attach() end
end

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local function read_settings(settings)
	source_name = obs.obs_data_get_string(settings, "source")
	subfolders = obs.obs_data_get_bool(settings, "subfolders")
	watch_windows = obs.obs_data_get_bool(settings, "watch_windows")
	local opts = {
		enabled = obs.obs_data_get_bool(settings, "enabled"),
		grace = obs.obs_data_get_int(settings, "grace"),
		ignore = core.parse_list(obs.obs_data_get_string(settings, "ignore")),
		mapping = core.parse_mapping(obs.obs_data_get_string(settings, "mapping")),
	}
	if machine then
		machine:configure(opts)
	else
		machine = core.new_machine(opts)
	end
	-- Re-evaluate on the next tick (the ignore list may have changed).
	tracker:reset_applied()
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
game, or "Desktop").]]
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
	restore_format()
	detach()
end
