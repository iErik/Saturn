--!strict
-- The Pleamar Shell's logic: everything that is not drawing (docs/architecture.md §3).
--
--   * the saturnctl bridge: `saturnctl subscribe compositor` gives the
--     Workspaces and Windows, one JSON event per line; `saturnctl
--     activate-workspace <id>` and `focus-window <id>` act on them
--     (docs/saturnctl-protocol.md, "CLI as a transport"); the dock's icons
--     come from Pleamar's `apps` service (the installed `.desktop` entries);
--   * brightness: ddcutil (DDC/CI) for external monitors, Pleamar's
--     `brightness` service for a laptop's own panel;
--   * audio, and Wi-Fi and Bluetooth: the radios, joining a network,
--     connecting a device and answering its pairing questions, through
--     Pleamar's services;
--   * Settings: the Active Skin and the pin, kept in this scene's folder.

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

-- An event's argument: the scene's events name what they carry
-- (`event activate(i)`), and arrive as a table by name; a bare value is
-- taken as it is.
local function arg(payload: any, name: string, position: number?): any
	if type(payload) == "table" then
		local v = payload[name]
		if v == nil then
			v = payload[position or 1]
		end
		return v
	end
	return payload
end

---------------------------------------------------------------------------
-- The Control Center's motion
---------------------------------------------------------------------------

-- How long the Control Center's glass takes to grow, shrink or change page.
local GROW_MS = 390

-- What closing the Control Center does (defined with its handlers, below).
local cc_closed: () -> ()
-- Closing the colour picker (defined with it, below).
local picker_close: () -> ()

-- `cc_moving` holds the glass's screenshots while the Control Center grows,
-- shrinks, changes page or resizes (saturn.plm); each move extends it.
-- Take the single open-panel capture only after the 300 ms glass animation has
-- settled so `wlr-screencopy` never sees a 1-frame-lagged moving edge.
local PEEK_AT_MS, PEEK_MS = 315, 65
local moving_token = 0
local function moving()
	moving_token += 1
	local token = moving_token
	fact.cc_moving = true
	fact.cc_peek = false
	-- One screenshot near the end of the motion, if it leaves something
	-- open (saturn.plm, `cc_peek`).
	after(PEEK_AT_MS, function()
		if token == moving_token and (fact.cc_open or fact.toolbar_open) then
			fact.cc_peek = true
			after(PEEK_MS, function()
				fact.cc_peek = false
			end)
		end
	end)
	after(GROW_MS, function()
		if token == moving_token then
			fact.cc_moving = false
		end
	end)
end

---------------------------------------------------------------------------
-- Monitor copies
---------------------------------------------------------------------------

-- The scene repeats the pill on each monitor (`screens: each`); each copy has
-- a screen index and a monitor name, which is an Output's name in saturnctl.
local MAX_SCREENS = 4

local function screen_names(): { [string]: number }
	local by_name = {}
	for i = 0, MAX_SCREENS - 1 do
		local name = text["screen." .. i .. ".name"]
		if name and name ~= "" then
			by_name[name] = i
		end
	end
	return by_name
end

local function screen_name(index: number): string?
	local name = text["screen." .. index .. ".name"]
	if name and name ~= "" then
		return name
	end
	return nil
end

---------------------------------------------------------------------------
-- Workspaces, from saturnctl
---------------------------------------------------------------------------

local MAX_WORKSPACES = 32
local publish_workspaces: () -> ()
local workspaces = {} -- the last list saturnctl sent, protocol objects
local windows = {} -- the same, for Windows

---------------------------------------------------------------------------
-- The dock: the apps with Windows on each monitor's active Workspace
---------------------------------------------------------------------------

local MAX_DOCK = 24
local GENERIC_ICON = "application-x-executable"

-- An app id (lower case) -> its icon, from the `.desktop` entries: by the
-- entry's file name (`org.gnome.Nautilus`, which is the app id its Windows
-- give), by the last part of it (`nautilus`), and by its StartupWMClass.
local app_icons: { [string]: string } = {}

sys.watch("apps", function(list)
	local icons = {}
	for _, app in list or {} do
		local icon = app.icon
		if type(icon) == "string" and icon ~= "" then
			local id = string.lower(app.id or "")
			local short = string.match(id, "([^%.]+)$") or id
			local wm = string.lower(app.wmclass or "")
			for _, key in { short, wm, id } do
				if key ~= "" then
					icons[key] = icon
				end
			end
		end
	end
	app_icons = icons
	publish_workspaces()
end)

local PINBOARD_ICON = "../../apps/pinboard/icons/saturn.pinboard.svg"
local SETTINGS_ICON = "icons/settings.svg"

local function icon_for(app_id: string): string
	if app_id == "" then
		return GENERIC_ICON
	end
	local id = string.lower(app_id)
	if id == "saturn.pinboard" then
		return app_icons[id] or PINBOARD_ICON
	end
	if id == "saturn.settings" then
		return app_icons[id] or SETTINGS_ICON
	end
	return app_icons[id] or app_icons[string.match(id, "([^%.]+)$") or id] or id
end

-- The order of windows that have no place in a scrolling layout (floating
-- ones, and every one on a Compositor without columns): the order in which
-- each was first seen, so icons don't move about while Windows come and go.
local seen_order: { [string]: number } = {}
local seen_next = 0

-- Builds `model.dock` for the active Workspace of each monitor copy, one icon
-- per Window, in the order of niri's columns (left to right, then top to
-- bottom within a column), floating Windows after them; returns how many
-- each copy shows.
local function publish_dock(by_name: { [string]: number }): { number }
	local active_ws: { [string]: number } = {} -- Workspace id -> screen index
	for _, w in workspaces do
		local scr = by_name[w.output]
		if w.is_active and scr then
			active_ws[w.id] = scr
		end
	end

	local rows = {}
	local has_settings_win = false
	local settings_is_focused = false
	for _, win in windows do
		local app = win.app_id or ""
		if app == "saturn.settings" then
			has_settings_win = true
			if win.is_focused == true then
				settings_is_focused = true
			end
			continue
		end
		local scr = active_ws[win.workspace_id or ""]
		if scr then
			if not seen_order[win.id] then
				seen_next += 1
				seen_order[win.id] = seen_next
			end
			table.insert(rows, {
				key = win.id,
				id = win.id,
				scr = scr,
				icon = icon_for(app),
				name = if app ~= "" then app else "Window",
				focused = win.is_focused == true,
				urgent = win.is_urgent == true,
				column = tonumber(win.column) or 0,
				row = tonumber(win.row) or 0,
				order = seen_order[win.id],
			})
		end
	end
	fact.settings_open_win = has_settings_win
	fact.settings_focused = settings_is_focused
	table.sort(rows, function(a, b)
		if a.scr ~= b.scr then
			return a.scr < b.scr
		end
		-- In the layout first, by column and then row; floating after.
		local a_tiled, b_tiled = a.column > 0, b.column > 0
		if a_tiled ~= b_tiled then
			return a_tiled
		end
		if a.column ~= b.column then
			return a.column < b.column
		end
		if a.row ~= b.row then
			return a.row < b.row
		end
		return a.order < b.order
	end)
	while #rows > MAX_DOCK do
		table.remove(rows)
	end
	model.dock = rows

	local counts = {}
	for i = 1, MAX_SCREENS do
		counts[i] = 0
	end
	for _, r in rows do
		counts[r.scr + 1] += 1
	end
	return counts
end

function publish_workspaces()
	local by_name = screen_names()
	local rows = {}
	for _, w in workspaces do
		if #rows >= MAX_WORKSPACES then
			break
		end
		table.insert(rows, {
			id = w.id,
			scr = by_name[w.output] or -1,
			idx = w.index,
			active = w.is_active == true,
			urgent = w.is_urgent == true,
		})
	end
	table.sort(rows, function(a, b)
		if a.scr ~= b.scr then
			return a.scr < b.scr
		end
		return a.idx < b.idx
	end)
	model.ws = rows

	-- Per monitor copy: how many Workspaces it shows, the place (from 0) of
	-- the active one, which its indicator glides to, and how many dock icons.
	local docks = publish_dock(by_name)
	local strips = {}
	for i = 1, MAX_SCREENS do
		strips[i] = { n = 0, active = -1, dock_n = docks[i] }
	end
	for _, row in rows do
		local strip = strips[row.scr + 1]
		if strip then
			if row.active then
				strip.active = strip.n
			end
			strip.n += 1
		end
	end
	model.strip = strips
end

local RETRY_MIN, RETRY_MAX = 1000, 10000
local retry_ms = RETRY_MIN

local function on_event_line(line: string)
	local ok, msg = pcall(json.decode, line)
	if not ok or type(msg) ~= "table" then
		return
	end
	retry_ms = RETRY_MIN
	fact.daemon_up = true
	if msg.event == "state" then
		workspaces = msg.data.workspaces or {}
		windows = msg.data.windows or {}
		publish_workspaces()
	elseif msg.event == "workspaces.changed" then
		workspaces = msg.data or {}
		publish_workspaces()
	elseif msg.event == "windows.changed" then
		windows = msg.data or {}
		publish_workspaces()
	end
end

-- Runs `saturnctl subscribe` and starts it again, with backoff, whenever it
-- ends: the Daemon is not running yet, or went away.
local subscribe: () -> ()

local function retry_later(why: string)
	fact.daemon_up = false
	workspaces = {}
	windows = {}
	publish_workspaces()
	log(why .. "; trying again in " .. retry_ms .. " ms")
	after(retry_ms, subscribe)
	retry_ms = math.min(retry_ms * 2, RETRY_MAX)
end

function subscribe()
	local ok, err = pcall(spawn, "saturnctl", { "subscribe", "compositor" }, on_event_line, function(_, code)
		retry_later("saturnctl subscribe ended (" .. tostring(code) .. ")")
	end)
	if not ok then
		-- Not installed, or not on PATH (`make install` in saturnctl/).
		retry_later("cannot run saturnctl: " .. tostring(err))
	end
end

-- A dock icon: focus its Window.
on("dock_pick", function(i)
	local r = model.dock[arg(i, "i") + 1]
	if r then
		run("saturnctl", { "focus-window", r.id }, nil, { output = false })
	end
end)

on("activate", function(i)
	local row = model.ws[arg(i, "i") + 1]
	if row then
		run("saturnctl", { "activate-workspace", row.id }, nil, { output = false })
	end
end)

---------------------------------------------------------------------------
-- Brightness: ddcutil for external monitors, the backlight for a laptop's
---------------------------------------------------------------------------

local ddc_bus: { [string]: string } = {} -- Output name -> I2C bus number
local ddc_level: { [string]: { cur: number, max: number } } = {}
local ddc_busy: { [string]: boolean } = {}
local ddc_pending: { [string]: number } = {} -- the latest value asked for, not written yet
local backlight = { present = false, level = 0 }

local function is_internal(name: string): boolean
	return string.find(name, "^eDP") ~= nil or string.find(name, "^LVDS") ~= nil or string.find(name, "^DSI") ~= nil
end

local last_mon = ""

local function publish_brightness()
	local rows = {}
	for i = 0, MAX_SCREENS - 1 do
		local name = screen_name(i)
		local row = { light = 0.5, has_light = false }
		if name and is_internal(name) and backlight.present then
			row = { light = backlight.level, has_light = true }
		elseif name and ddc_bus[name] and ddc_level[name] then
			local l = ddc_level[name]
			row = { light = l.cur / math.max(l.max, 1), has_light = true }
		end
		table.insert(rows, row)
	end
	-- Only when something changed: rewriting the model redraws whatever reads
	-- it, and this runs on every ddcutil answer and every few seconds.
	local key = json.encode(rows)
	if key ~= last_mon then
		last_mon = key
		model.mon = rows
	end
end

-- `ddcutil detect --brief`: blocks with "I2C bus: /dev/i2c-6" and
-- "DRM connector: card1-HDMI-A-1".
local function parse_detect(out: string): { [string]: string }
	local buses = {}
	local bus: string? = nil
	for line in string.gmatch(out, "[^\n]+") do
		local b = string.match(line, "I2C bus:%s*/dev/i2c%-(%d+)")
		if b then
			bus = b
		end
		local connector = string.match(line, "DRM connector:%s*card%d+%-(%S+)")
		if connector and bus then
			buses[connector] = bus
			bus = nil
		end
	end
	return buses
end

-- `ddcutil getvcp 10 --brief`: "VCP 10 C 50 100".
local function read_ddc(name: string)
	local bus = ddc_bus[name]
	if not bus or ddc_busy[name] then
		return
	end
	ddc_busy[name] = true
	run("ddcutil", { "--bus", bus, "getvcp", "10", "--brief" }, function(out, code)
		ddc_busy[name] = false
		local cur, max = string.match(out or "", "VCP%s+10%s+C%s+(%d+)%s+(%d+)")
		if code == 0 and cur then
			ddc_level[name] = { cur = tonumber(cur) :: number, max = tonumber(max) :: number }
		else
			log("ddcutil could not read " .. name .. "'s brightness")
		end
		publish_brightness()
	end)
end

-- ddcutil takes a few hundred ms a call, so a dragged slider writes only the
-- latest value, one write at a time per monitor.
local function write_ddc(name: string)
	local bus = ddc_bus[name]
	local value = ddc_pending[name]
	if not bus or not value or ddc_busy[name] then
		return
	end
	ddc_pending[name] = nil
	ddc_busy[name] = true
	run("ddcutil", { "--bus", bus, "setvcp", "10", tostring(value), "--noverify" }, function(_, code)
		ddc_busy[name] = false
		if code ~= 0 then
			log("ddcutil could not set " .. name .. "'s brightness")
		end
		write_ddc(name)
	end, { output = false })
end

-- Sets screen `index`'s brightness, 0 to 1.
local function set_light(index: number, value: number)
	local name = screen_name(index)
	if not name then
		return
	end
	value = math.clamp(value, 0, 1)
	if is_internal(name) and backlight.present then
		sys.call("brightness.level", value)
		return
	end
	local level = ddc_level[name]
	if not level then
		return
	end
	local raw = math.floor(value * level.max + 0.5)
	level.cur = raw -- show it at once; the monitor catches up
	publish_brightness()
	ddc_pending[name] = raw
	write_ddc(name)
end

local function light_of(index: number): number?
	local rows = model.mon
	local row = rows and rows[index + 1]
	if row and row.has_light then
		return row.light
	end
	return nil
end

on("set_light", function(v)
	set_light(fact.cc_screen, arg(v, "v"))
end)

on("light_wheel", function(p)
	local index, notches = arg(p, "s", 1), arg(p, "n", 2)
	local now = light_of(index)
	if now then
		set_light(index, now + (if notches > 0 then 0.05 else -0.05))
	end
end)

sys.watch("brightness", function(b)
	backlight = { present = b.present == true, level = b.level or 0 }
	publish_brightness()
end)

run("ddcutil", { "detect", "--brief" }, function(out, code)
	if code ~= 0 then
		log("ddcutil detect failed; external monitors' brightness is not available")
		return
	end
	ddc_bus = parse_detect(out or "")
	for name in ddc_bus do
		read_ddc(name)
	end
end)

---------------------------------------------------------------------------
-- Audio: output & input volume, mute, and device selection
---------------------------------------------------------------------------

local MAX_AUDIO_DEVS = 12
local audio_out_rows: { any } = {}
local audio_in_rows: { any } = {}

local function active_device_name(rows: { any }, empty_label: string): string
	for _, r in rows do
		if r.active and type(r.name) == "string" and r.name ~= "" then
			return r.name
		end
	end
	if #rows == 0 then
		return empty_label
	end
	return rows[1].name or empty_label
end

local function publish_sound_status()
	if fact.sound_tab == "input" then
		text.sound_status = active_device_name(audio_in_rows, "No input device")
	else
		text.sound_status = active_device_name(audio_out_rows, "No output device")
	end
end

local function build_audio_rows(list: any): { any }
	local rows: { any } = {}
	if type(list) ~= "table" then
		return rows
	end
	for _, d in list do
		if #rows >= MAX_AUDIO_DEVS then
			break
		end
		if type(d) == "table" and d.id ~= nil then
			local label = if type(d.name) == "string" and d.name ~= "" then d.name else tostring(d.id)
			table.insert(rows, {
				key = tostring(d.id),
				id = d.id,
				name = label,
				active = d.default == true,
			})
		end
	end
	return rows
end

sys.watch("audio", function(state)
	if type(state) ~= "table" then
		return
	end
	local prev_out_n = fact.audio_out_n
	local prev_in_n = fact.audio_in_n
	audio_out_rows = build_audio_rows(state.outputs)
	audio_in_rows = build_audio_rows(state.inputs)
	model.audio_outs = audio_out_rows
	model.audio_ins = audio_in_rows
	fact.audio_out_n = #audio_out_rows
	fact.audio_in_n = #audio_in_rows
	if fact.cc_open and fact.cc_page == "sound" and (prev_out_n ~= fact.audio_out_n or prev_in_n ~= fact.audio_in_n) then
		moving()
	end
	publish_sound_status()
end)

on("fact:sound_tab", function()
	moving()
	publish_sound_status()
end)

on("set_volume", function(v)
	sys.call("audio.volume", math.clamp(arg(v, "v"), 0, 1))
end)

on("volume_wheel", function(n)
	local notches = arg(n, "n")
	sys.call("audio.step", if notches > 0 then 0.05 else -0.05)
end)

on("toggle_mute", function()
	sys.call("audio.mute")
end)

on("set_input_volume", function(v)
	pcall(sys.call, "audio.input", math.clamp(arg(v, "v"), 0, 1))
end)

on("toggle_input_mute", function()
	pcall(sys.call, "audio.input_mute")
end)

on("audio_out_pick", function(i)
	local r = audio_out_rows[(tonumber(arg(i, "i")) or -1) + 1]
	if r and r.id ~= nil then
		local ok, err = pcall(sys.call, "audio.default", r.id)
		if not ok then
			log("could not select audio output: " .. tostring(err))
		end
	end
end)

on("audio_in_pick", function(i)
	local r = audio_in_rows[(tonumber(arg(i, "i")) or -1) + 1]
	if r and r.id ~= nil then
		local ok, err = pcall(sys.call, "audio.default", r.id)
		if not ok then
			log("could not select audio input: " .. tostring(err))
		end
	end
end)

---------------------------------------------------------------------------
-- Wi-Fi: the radio, and joining a network from the Control Center's page
---------------------------------------------------------------------------

-- Joining takes seconds and does not wait: it has worked when the network
-- turns active. With iwd a failure says why (`error`); with NetworkManager
-- it never does, so a join that is not active after JOIN_MS has failed.
local JOIN_MS = 25000
-- `error` is about the last attempt, so it may still hold the previous one's
-- for a moment after a new one starts.
local ERROR_GRACE_MS = 1500
local SCAN_MS = 10000

local MAX_NETS = 12

local net: any = { wifi = false, kind = "none", name = "", error = "none", networks = {} }
local wifi_rows: { any } = {} -- the page's list, as `nets` holds it
local last_wifi_rows = ""
local joining: any = nil -- { ssid, with_password, armed }
local join_token = 0
local failed_ssid: string? = nil

local function publish_wifi_status()
	local s
	if not net.wifi then
		s = "Off"
	elseif joining then
		s = "Connecting to " .. joining.ssid .. "…"
	elseif failed_ssid then
		s = if fact.wifi_prompt then "Wrong password? Try again" else "Couldn't join " .. failed_ssid
	elseif net.kind == "wifi" and net.name ~= "" then
		s = "Connected to " .. net.name
	elseif net.kind == "wired" then
		s = "Using a wired connection"
	else
		s = "Not connected"
	end
	text.wifi_status = s
end

local function ask_password(ssid: string)
	moving()
	text.wifi_target = ssid
	text.wifi_pw = ""
	fact.wifi_prompt = true
	focus("wifi_pw")
end

local function close_prompt()
	moving()
	fact.wifi_prompt = false
	text.wifi_pw = ""
	focus()
end

local function join_failed(ssid: string, ask_again: boolean)
	joining = nil
	failed_ssid = ssid
	if ask_again then
		-- NetworkManager keeps what it was given as a saved network: forget it,
		-- so the next try asks for the password again.
		pcall(sys.call, "network.forget", ssid)
		ask_password(ssid)
	end
	publish_wifi_status()
end

local function join(ssid: string, password: string?)
	join_token += 1
	local token = join_token
	failed_ssid = nil
	joining = { ssid = ssid, with_password = password ~= nil, armed = false }
	local ok, err
	if password then
		ok, err = pcall(sys.call, "network.connect", ssid, password)
	else
		ok, err = pcall(sys.call, "network.connect", ssid)
	end
	if not ok then
		log("could not join " .. ssid .. ": " .. tostring(err))
		joining = nil
		failed_ssid = ssid
		publish_wifi_status()
		return
	end
	after(ERROR_GRACE_MS, function()
		if joining and join_token == token then
			joining.armed = true
		end
	end)
	after(JOIN_MS, function()
		if joining and join_token == token then
			join_failed(ssid, joining.with_password)
		end
	end)
	publish_wifi_status()
end

-- The page's list: named networks only (a hidden one cannot be picked by
-- name), one per name, connected first, then saved, then strongest.
local function publish_networks()
	local by_ssid: { [string]: any } = {}
	for _, w in net.networks do
		local ssid = w.ssid or ""
		if ssid ~= "" then
			-- Reported as 0..1 by this service, though its reference says 0..100.
			local s = w.strength or 0
			local pct = if s <= 1 then s * 100 else s
			local row = by_ssid[ssid]
			if not row then
				row = { ssid = ssid, strength = pct, secure = w.secure == true, known = false, active = false }
				by_ssid[ssid] = row
			end
			row.strength = math.max(row.strength, pct)
			row.known = row.known or w.known == true
			row.active = row.active or w.active == true
		end
	end
	local rows = {}
	for _, row in by_ssid do
		table.insert(rows, row)
	end
	local function rank(r: any): number
		return if r.active then 0 elseif r.known then 1 else 2
	end
	table.sort(rows, function(a, b)
		if rank(a) ~= rank(b) then
			return rank(a) < rank(b)
		end
		if a.strength ~= b.strength then
			return a.strength > b.strength
		end
		return a.ssid < b.ssid
	end)
	while #rows > MAX_NETS do
		table.remove(rows)
	end
	wifi_rows = rows
	local key = json.encode(rows)
	if key ~= last_wifi_rows then
		last_wifi_rows = key
		model.nets = rows
		fact.wifi_n = #rows
	end
end

sys.watch("network", function(n)
	net = {
		wifi = n.wifi == true,
		kind = n.kind or "none",
		name = n.name or "",
		error = n.error or "none",
		networks = n.networks or {},
	}
	if joining then
		local joined = net.kind == "wifi" and net.name == joining.ssid
		for _, w in net.networks do
			if w.active and w.ssid == joining.ssid then
				joined = true
			end
		end
		if joined then
			joining = nil
			failed_ssid = nil
		elseif joining.armed and net.error ~= "none" then
			join_failed(joining.ssid, net.error == "password" or joining.with_password)
		end
	end
	publish_networks()
	publish_wifi_status()
end)

on("toggle_wifi", function()
	sys.call("network.wifi", not net.wifi)
end)

-- A network of the page's list, by its place in `nets`.
on("wifi_pick", function(i)
	local w = wifi_rows[arg(i, "i") + 1]
	if not w or w.active or joining then
		return
	end
	if w.known or not w.secure then
		join(w.ssid, nil)
	else
		failed_ssid = nil
		ask_password(w.ssid)
		publish_wifi_status()
	end
end)

on("wifi_join", function()
	local password = text.wifi_pw or ""
	if password == "" then
		return
	end
	local ssid = text.wifi_target
	close_prompt()
	join(ssid, password)
end)

on("wifi_disconnect", function()
	failed_ssid = nil
	pcall(sys.call, "network.disconnect")
end)

on("wifi_cancel", function()
	close_prompt()
	failed_ssid = nil
	publish_wifi_status()
end)

-- While the page is open the list is kept fresh.
local scan_token = 0
local function scan_wifi()
	scan_token += 1
	local token = scan_token
	local function again()
		if token ~= scan_token or not fact.cc_open or fact.cc_page ~= "wifi" then
			return
		end
		if net.wifi then
			pcall(sys.call, "network.scan")
		end
		after(SCAN_MS, again)
	end
	again()
end

---------------------------------------------------------------------------
-- Bluetooth: the radio, the page's device list, connecting and pairing
---------------------------------------------------------------------------

local MAX_BT = 16
-- Connecting may pair first, which can wait on someone typing a code: the
-- deadline only runs out while no pairing question is open.
local CONNECT_MS = 30000

local bt: any = { present = false, powered = false, discovering = false, devices = {}, pairing = "none", pairing_id = nil }
local bt_rows: { any } = {}
local connecting: any = nil -- { address, name }
local connect_token = 0
local bt_failed: string? = nil
local bt_note: string? = nil -- a passing word, such as a code that was refused
local last_bt_rows = ""

local function looks_like_address(s: string): boolean
	return string.match(s, "^%x%x[:%-]%x%x[:%-]%x%x") ~= nil
end

local function publish_bt()
	-- The devices the page lists: connected ones, paired ones, and the ones in
	-- range that have a name (the nameless ones are mostly not for people).
	local rows = {}
	local connected = 0
	for _, d in bt.devices do
		local name = d.name or ""
		local named = name ~= "" and not looks_like_address(name)
		if d.connected then
			connected += 1
		end
		if d.connected or d.paired or named then
			table.insert(rows, {
				name = if named then name else d.address,
				address = d.address,
				connected = d.connected == true,
				paired = d.paired == true,
				battery = d.battery or -1,
				busy = connecting ~= nil and connecting.address == d.address,
			})
		end
	end
	local function rank(r: any): number
		return if r.connected then 0 elseif r.paired then 1 else 2
	end
	table.sort(rows, function(a, b)
		if rank(a) ~= rank(b) then
			return rank(a) < rank(b)
		end
		return string.lower(a.name) < string.lower(b.name)
	end)
	while #rows > MAX_BT do
		table.remove(rows)
	end
	bt_rows = rows
	fact.bt_n = connected
	-- Scanning reports often: only rewrite the list when it changed.
	local key = json.encode(rows)
	if key ~= last_bt_rows then
		last_bt_rows = key
		model.bt_list = rows
		fact.bt_list_n = #rows
	end

	local s
	if not bt.present then
		s = "Unavailable"
	elseif not bt.powered then
		s = "Off"
	elseif bt_note then
		s = bt_note
	elseif connecting then
		s = if bt.pairing ~= "none" then "Pairing with " .. connecting.name .. "…" else "Connecting to " .. connecting.name .. "…"
	elseif bt_failed then
		s = "Couldn't connect to " .. bt_failed
	elseif bt.discovering then
		s = "Searching for devices…"
	elseif connected > 0 then
		s = connected .. " connected"
	else
		s = "No devices connected"
	end
	text.bt_status = s
end

local function device(address: string): any
	for _, d in bt.devices do
		if d.address == address then
			return d
		end
	end
	return nil
end

local function connect_over(ok: boolean)
	if connecting and not ok then
		bt_failed = connecting.name
	end
	connecting = nil
	publish_bt()
end

local function wait_connect(token: number)
	after(CONNECT_MS, function()
		if not connecting or connect_token ~= token then
			return
		end
		if bt.pairing ~= "none" then
			wait_connect(token)
		else
			connect_over(false)
		end
	end)
end

-- Searching while the Bluetooth page is open, and only then.
local scanning = false
local function want_scan()
	local want = fact.cc_open and fact.cc_page == "bluetooth" and bt.powered
	if want ~= scanning then
		scanning = want
		pcall(sys.call, "bluetooth.scan", want)
	end
end

sys.watch("bluetooth", function(b)
	local asked_before, id_before = bt.pairing, bt.pairing_id
	bt = {
		present = b.present == true,
		powered = b.powered == true,
		discovering = b.discovering == true,
		devices = b.devices or {},
		pairing = b.pairing or "none",
		pairing_id = b.pairing_id,
	}

	-- A pairing question needs whoever sits there: show it, on the monitor
	-- the Control Center was last opened on.
	if bt.pairing ~= "none" and (bt.pairing ~= asked_before or bt.pairing_id ~= id_before) then
		bt_note = nil
		if not fact.cc_open then
			if fact.cc_screen < 0 then
				fact.cc_screen = 0
			end
			fact.cc_open = true
		end
		fact.cc_page = "bluetooth"
		if bt.pairing == "pin" or bt.pairing == "passkey" then
			text.bt_code = ""
			focus("bt_code")
		end
	elseif bt.pairing == "none" and asked_before ~= "none" then
		text.bt_code = ""
		bt_note = nil
		focus()
	end

	if connecting then
		local d = device(connecting.address)
		if d and d.connected then
			connecting = nil
			bt_failed = nil
		end
	end
	want_scan()
	publish_bt()
end)

on("toggle_bt", function()
	sys.call("bluetooth.power", not bt.powered)
end)

-- A device of the page's list, by its place in `bt_list`.
on("bt_pick", function(i)
	local d = bt_rows[arg(i, "i") + 1]
	if not d then
		return
	end
	if d.connected then
		pcall(sys.call, "bluetooth.disconnect", d.address)
		return
	end
	if connecting then
		return
	end
	bt_failed = nil
	connect_token += 1
	connecting = { address = d.address, name = d.name }
	local ok, err = pcall(sys.call, "bluetooth.connect", d.address)
	if not ok then
		log("could not connect " .. d.name .. ": " .. tostring(err))
		connect_over(false)
		return
	end
	wait_connect(connect_token)
	publish_bt()
end)

-- Answering a pairing question, naming the question it answers.
on("bt_answer", function()
	if bt.pairing_id == nil then
		return
	end
	local ok = pcall(sys.call, "bluetooth.answer", bt.pairing_id, text.bt_code or "")
	if not ok then
		bt_note = "That code is not valid"
		text.bt_code = ""
		focus("bt_code")
		publish_bt()
	end
end)

on("bt_yes", function()
	if bt.pairing_id ~= nil then
		pcall(sys.call, "bluetooth.confirm", bt.pairing_id)
	end
end)

on("bt_no", function()
	if bt.pairing_id ~= nil then
		pcall(sys.call, "bluetooth.cancel", bt.pairing_id)
	end
	connect_over(false)
end)

---------------------------------------------------------------------------
-- The Control Center
---------------------------------------------------------------------------

-- What closing the Control Center does, whoever closes it (a rule, or this
-- logic: a fact the logic writes fires no handler of its own).
function cc_closed()
	-- Closed with a question open: say no to it rather than leave BlueZ
	-- waiting for an answer nobody can see.
	if bt.pairing ~= "none" and bt.pairing_id ~= nil then
		pcall(sys.call, "bluetooth.cancel", bt.pairing_id)
	end
	fact.clip_confirm = false
	fact.wx_editing = false
	-- Back to the main page once the glass has shrunk away.
	after(GROW_MS, function()
		if not fact.cc_open then
			fact.cc_page = "main"
			if fact.wifi_prompt then
				close_prompt()
			end
			failed_ssid = nil
			bt_failed = nil
			publish_wifi_status()
			publish_bt()
		end
	end)
end

on("fact:cc_open", function(open)
	-- The toolbar and the Control Center close each other, whoever opens
	-- one (a button, or a pairing question opening the Control Center),
	-- except for the clipboard page, which opens above the toolbar.
	if open and fact.toolbar_open and fact.cc_page ~= "clipboard" then
		fact.toolbar_open = false
	end
	if open then
		picker_close()
	end
	moving()
	want_scan()
	if not open then
		cc_closed()
		return
	end
	if fact.cc_page == "wifi" then
		scan_wifi()
	end
	-- Opening reads the monitor's brightness again: someone may have changed
	-- it from its own buttons. Only once the panel has finished growing:
	-- ddcutil answers in about 200 ms, and a slider that jumped while the glass
	-- was still rising read as a stutter.
	after(GROW_MS, function()
		local name = screen_name(fact.cc_screen)
		if fact.cc_open and name and ddc_bus[name] then
			read_ddc(name)
		end
	end)
end)

-- The toolbar grows and shrinks the glass as well.
---------------------------------------------------------------------------
-- The colour picker
---------------------------------------------------------------------------

-- Picking is picker.plm's, a pleamar process of its own: a clear cover over
-- every monitor with a magnifier at the cursor. Its logic (picker.luau)
-- reads the pixel clicked with scripts/color.sh and grim, and sends it back
-- as `color_picked`; Escape sends `color_cancel`. (hyprpicker would have done it all, but
-- it needs ext-image-copy-capture-v1, which niri does not offer.) The colour
-- is copied in the chosen model, worked out here from its red, green and
-- blue.
local MODELS = { "hex", "rgb", "hsl", "hsv", "oklch", "cmyk" }
local COPIED_MS = 1200
local picked: { number }? = nil -- red, green, blue: 0 to 255
-- What the floor shows: the colour picked, or while picking the one under
-- the pointer (`color_hover`).
local shown: { number }? = nil
local color_code = ""
local picker_token = 0
local copied_token = 0

local function round(x: number): number
	return math.floor(x + 0.5)
end

local function color_text(model: string, r: number, g: number, b: number): string
	if model == "hex" then
		return string.format("#%02X%02X%02X", r, g, b)
	elseif model == "rgb" then
		return string.format("rgb(%d, %d, %d)", r, g, b)
	end
	local rf, gf, bf = r / 255, g / 255, b / 255
	local mx, mn = math.max(rf, gf, bf), math.min(rf, gf, bf)
	local d = mx - mn
	local h = 0
	if d > 0 then
		if mx == rf then
			h = ((gf - bf) / d) % 6
		elseif mx == gf then
			h = (bf - rf) / d + 2
		else
			h = (rf - gf) / d + 4
		end
		h *= 60
	end
	if model == "hsl" then
		local l = (mx + mn) / 2
		local s = if d == 0 then 0 else d / (1 - math.abs(2 * l - 1))
		return string.format("hsl(%d, %d%%, %d%%)", round(h) % 360, round(s * 100), round(l * 100))
	elseif model == "hsv" then
		local s = if mx == 0 then 0 else d / mx
		return string.format("hsv(%d, %d%%, %d%%)", round(h) % 360, round(s * 100), round(mx * 100))
	elseif model == "cmyk" then
		local k = 1 - mx
		if k >= 1 then
			return "cmyk(0%, 0%, 0%, 100%)"
		end
		local function ch(c: number): number
			return round((1 - c - k) / (1 - k) * 100)
		end
		return string.format("cmyk(%d%%, %d%%, %d%%, %d%%)", ch(rf), ch(gf), ch(bf), round(k * 100))
	end
	-- OKLCH: sRGB made linear, to OKLab (Björn Ottosson's matrices), to
	-- lightness, chroma and hue.
	local function lin(c: number): number
		return if c <= 0.04045 then c / 12.92 else ((c + 0.055) / 1.055) ^ 2.4
	end
	local lr, lg, lb = lin(rf), lin(gf), lin(bf)
	local l_ = (0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb) ^ (1 / 3)
	local m_ = (0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb) ^ (1 / 3)
	local s_ = (0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb) ^ (1 / 3)
	local L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
	local A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
	local B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
	local C = math.sqrt(A * A + B * B)
	if C < 0.0005 then
		return string.format("oklch(%.1f%% 0 0)", L * 100)
	end
	return string.format("oklch(%.1f%% %.3f %.1f)", L * 100, C, math.deg(math.atan2(B, A)) % 360)
end

local function show_color()
	if shown then
		color_code = color_text(fact.color_model, shown[1], shown[2], shown[3])
		text.color_code = color_code
	end
end

-- Shows `rgb` (red, green, blue, 0 to 255) in the square and the code; nil
-- shows nothing.
local function show_rgb(rgb: { number }?)
	shown = rgb
	if rgb then
		fact.color_r = rgb[1] / 255
		fact.color_g = rgb[2] / 255
		fact.color_b = rgb[3] / 255
		fact.color_set = true
		show_color()
	else
		fact.color_set = false
	end
end

local function unpack_rgb(n: number): { number }
	return { math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256 }
end

local function copy_color()
	if not picked then
		return
	end
	run("wl-copy", { color_code }, nil, { output = false })
	fact.color_copied = true
	copied_token += 1
	local token = copied_token
	after(COPIED_MS, function()
		if token == copied_token then
			fact.color_copied = false
		end
	end)
end

-- The cover is its own pleamar process (picker.plm), started with the Shell
-- and told to pick with `--say`. It ends with the Shell's logic, so none is
-- left behind. (Don't ask an old one to quit first: a test film of this
-- scene would then stop the running Shell's.)
local PICKER = "saturn-picker"

local function say_picker(what: string)
	run("pleamar", { "--say", PICKER, what }, nil, { output = false })
end

do
	local ok, err = pcall(spawn, "pleamar", { "--scene", "picker.plm", "--no-hud", "--answer-as", PICKER }, function() end, function(_, code)
		log("colour picker: its cover's process ended", code)
	end)
	if not ok then
		log("colour picker: could not start its cover", err)
	end
end

local function stop_picking()
	picker_token += 1
	if fact.picking then
		say_picker("fact picking false")
	end
	fact.picking = false
end

local function start_picking()
	picker_token += 1
	fact.picking = true
	say_picker("fact picking true")
end

-- From the cover (picker.luau): the colour clicked, as red × 65536 + green ×
-- 256 + blue.
on("color_picked", function(c)
	local rgb = arg(c, "c")
	picker_token += 1
	fact.picking = false
	if type(rgb) ~= "number" then
		return
	end
	picked = unpack_rgb(rgb)
	show_rgb(picked)
	copy_color()
end)

-- From the cover, while picking: the colour under the pointer, shown live
-- (not copied).
on("color_hover", function(c)
	local rgb = arg(c, "c")
	if fact.picking and type(rgb) == "number" then
		show_rgb(unpack_rgb(rgb))
	end
end)

-- Escape: back to the colour picked before, if any.
on("color_cancel", function()
	picker_token += 1
	fact.picking = false
	show_rgb(picked)
end)

function picker_close()
	if fact.picker_open then
		fact.picker_open = false
		moving()
	end
	stop_picking()
end

-- The pipette: opens the picker and starts picking, or closes it. It and the
-- Control Center close each other.
on("picker_toggle", function()
	if fact.picker_open then
		picker_close()
		return
	end
	if fact.cc_open then
		fact.cc_open = false
		cc_closed()
	end
	fact.picker_open = true
	moving()
	after(GROW_MS + 60, function()
		if fact.picker_open then
			start_picking()
		end
	end)
end)

on("color_pick", function()
	if fact.picker_open then
		start_picking()
	end
end)

on("color_copy", copy_color)

-- The model: a press moves on to the next; the wheel turns either way.
on("color_model_step", function(n)
	local step = if arg(n, "n") > 0 then 1 else -1
	local at = table.find(MODELS, fact.color_model) or 1
	fact.color_model = MODELS[(at - 1 + step) % #MODELS + 1]
	show_color()
end)

on("fact:toolbar_open", function(open)
	moving()
	-- The colour picker stands on it.
	if not open then
		picker_close()
	end
	-- Opening it closes the Control Center; closing it closes the clipboard
	-- page that stands on it.
	if fact.cc_open and (open or fact.cc_page == "clipboard") then
		fact.cc_open = false
		cc_closed()
	end
end)

---------------------------------------------------------------------------
-- The clipboard history, from cliphist
---------------------------------------------------------------------------

-- cliphist keeps it: `wl-paste --watch cliphist store`, started with the
-- session (the niri config). `cliphist list` prints `ID<TAB>preview`, newest
-- first; a picture's preview is `[[ binary data 12 KiB png 640x480 ]]`.
-- scripts/clip.sh copies an entry back and writes pictures' thumbnails.
local MAX_CLIPS = 50
local CLIP_SCRIPT = "scripts/clip.sh"

local function clip_preview(s: string): string
	s = string.gsub(s, "%s+", " ")
	s = string.match(s, "^%s*(.-)%s*$") or s
	if #s > 160 then
		s = string.sub(s, 1, 160)
	end
	return s
end

-- Which reading of the history is shown: a thumbnail that arrives for an
-- older one is dropped.
local clip_gen = 0

local function load_clips()
	clip_gen += 1
	local gen = clip_gen
	run("cliphist", { "list" }, function(out, code)
		if code ~= 0 or type(out) ~= "string" then
			model.clips = {}
			fact.clip_n = 0
			text.clip_status = "cliphist is not available"
			return
		end
		local rows = {}
		local total = 0
		for line in string.gmatch(out, "[^\n]+") do
			total += 1
			if #rows >= MAX_CLIPS then
				continue
			end
			local id, preview = string.match(line, "^(%d+)\t(.*)$")
			if id then
				local size, ext, dims = string.match(preview, "^%[%[ binary data ([%d%.]+ %a+) (%a+) ?([%dx]*) %]%]$")
				if ext then
					table.insert(rows, {
						key = id,
						id = id,
						image = true,
						words = "Image" .. (if dims ~= "" then " · " .. dims else "") .. " · " .. size,
						ext = string.lower(ext),
						thumb = "",
					})
				else
					table.insert(rows, { key = id, id = id, image = false, words = clip_preview(preview), thumb = "" })
				end
			end
		end
		model.clips = rows
		fact.clip_n = #rows
		text.clip_status = if #rows == 0
			then "Nothing copied yet"
			elseif total > #rows then "The latest " .. #rows .. " of " .. total
			elseif #rows == 1 then "1 item"
			else #rows .. " items"

		-- Thumbnails, written once each to a private folder. A model is
		-- written whole, so each one that arrives rewrites the list (only
		-- what changed reaches the scene).
		for _, r in rows do
			if r.image and string.match(r.ext, "^%a+$") then
				run("sh", { CLIP_SCRIPT, "thumb", r.id, r.ext }, function(path, c)
					path = string.match(path or "", "^%s*(.-)%s*$") or ""
					if c == 0 and path ~= "" and gen == clip_gen then
						r.thumb = path
						model.clips = rows
					end
				end)
			end
		end
	end)
end

-- The clipboard tool: opens the clipboard page above the toolbar on this
-- monitor, or closes it.
on("clip_toggle", function(s)
	local scr = arg(s, "s")
	moving()
	if fact.cc_open and fact.cc_page == "clipboard" and fact.cc_screen == scr then
		fact.cc_open = false
		cc_closed()
		return
	end
	picker_close()
	fact.cc_page = "clipboard"
	fact.cc_screen = scr
	fact.cc_open = true
	load_clips()
end)

-- Clear: the first press asks (the button reads "Clear all?" for a few
-- seconds), the second wipes the history and the thumbnails.
local CONFIRM_MS = 4000
local confirm_token = 0
on("clip_clear", function()
	if not fact.clip_confirm then
		fact.clip_confirm = true
		confirm_token += 1
		local token = confirm_token
		after(CONFIRM_MS, function()
			if token == confirm_token then
				fact.clip_confirm = false
	fact.wx_editing = false
			end
		end)
		return
	end
	confirm_token += 1
	fact.clip_confirm = false
	fact.wx_editing = false
	run("sh", { CLIP_SCRIPT, "wipe" }, function()
		load_clips()
	end)
end)

-- An entry: copy it back, and close the panel and the toolbar.
on("clip_pick", function(i)
	local r = model.clips[arg(i, "i") + 1]
	if not r then
		return
	end
	run("sh", { CLIP_SCRIPT, "copy", r.id }, nil, { output = false })
	moving()
	fact.cc_open = false
	cc_closed()
	fact.toolbar_open = false
end)

-- The Pinboard tool: focuses the open Pinboard Window via saturnctl if one is
-- already running, otherwise launches it detached from the Shell.
local PINBOARD_SCRIPT = "scripts/pinboard.sh"
local PINBOARD_APP_ID = "saturn.pinboard"

on("pinboard_open", function()
	moving()
	if fact.cc_open then
		fact.cc_open = false
		cc_closed()
	end
	fact.toolbar_open = false
	for _, win in windows do
		if win.app_id == PINBOARD_APP_ID and win.id then
			run("saturnctl", { "focus-window", tostring(win.id) })
			return
		end
	end
	run("sh", { PINBOARD_SCRIPT }, nil, { output = false })
end)

-- Saturn Settings: focuses the open Settings Window via saturnctl if one is
-- already running, otherwise launches it detached from the Shell.
local SETTINGS_SCRIPT = "scripts/settings.sh"
local SETTINGS_APP_ID = "saturn.settings"

on("settings_open", function()
	moving()
	if fact.cc_open then
		fact.cc_open = false
		cc_closed()
	end
	fact.toolbar_open = false
	for _, win in windows do
		if win.app_id == SETTINGS_APP_ID and win.id then
			run("saturnctl", { "focus-window", tostring(win.id) })
			return
		end
	end
	run("sh", { SETTINGS_SCRIPT }, nil, { output = false })
end)

-- Screenshot tool: closes the Toolbar / Control Center, then launches Snap on
-- the clicked monitor after a short delay so the collapsing Toolbar is not
-- captured in the screenshot.
local SNAP_SCRIPT = "scripts/snap.sh"

on("snap_open", function(s)
	moving()
	picker_close()
	if fact.cc_open then
		fact.cc_open = false
		cc_closed()
	end
	fact.toolbar_open = false
	local out_name = screen_name(arg(s, "s")) or ""
	run("sh", { SNAP_SCRIPT, out_name, "340" }, nil, { output = false })
end)

on("fact:cc_page", function(page)
	moving()
	want_scan()
	if page == "wifi" then
		scan_wifi()
	elseif fact.wifi_prompt then
		close_prompt()
	end
end)

---------------------------------------------------------------------------
-- Settings: the Active Skin, and whether the pill is pinned
---------------------------------------------------------------------------

local SETTINGS = "settings.json"
local SKINS = { liquid = true, frosted = true, classic = true }

local saved = sys.ask("files.read", SETTINGS, "json") or {}
if SKINS[saved.skin] then
	fact.skin = saved.skin
end
if type(saved.pinned) == "boolean" then
	fact.pinned = saved.pinned
end
if type(saved.light_mode) == "boolean" then
	fact.light_mode = saved.light_mode
end
if type(saved.use_custom_accent) == "boolean" then
	fact.use_custom_accent = saved.use_custom_accent
end
if type(saved.accent_r) == "number" then
	fact.accent_r = saved.accent_r
end
if type(saved.accent_g) == "number" then
	fact.accent_g = saved.accent_g
end
if type(saved.accent_b) == "number" then
	fact.accent_b = saved.accent_b
end
if type(saved.use_custom_tint) == "boolean" then
	fact.use_custom_tint = saved.use_custom_tint
end
if type(saved.tint_r) == "number" then
	fact.tint_r = saved.tint_r
end
if type(saved.tint_g) == "number" then
	fact.tint_g = saved.tint_g
end
if type(saved.tint_b) == "number" then
	fact.tint_b = saved.tint_b
end
if type(saved.tint_intensity) == "number" then
	fact.tint_intensity = saved.tint_intensity
end
if type(saved.corner_override) == "number" then
	fact.corner_override = saved.corner_override
end
if type(saved.blur_enabled) == "boolean" then
	fact.blur_enabled = saved.blur_enabled
end
if type(saved.blur_intensity) == "number" then
	fact.blur_intensity = saved.blur_intensity
end
if type(saved.blur_noise) == "number" then
	fact.blur_noise = saved.blur_noise
end
if type(saved.blur_saturation) == "number" then
	fact.blur_saturation = saved.blur_saturation
end
if type(saved.blur_frost) == "number" then
	fact.blur_frost = saved.blur_frost
end
if type(saved.refraction_intensity) == "number" then
	fact.refraction_intensity = saved.refraction_intensity
end
if type(saved.clock_24h) == "boolean" then
	fact.clock_24h = saved.clock_24h
end

local function save_settings()
	sys.call("files.write", SETTINGS, {
		skin = fact.skin,
		pinned = fact.pinned,
		light_mode = fact.light_mode,
		use_custom_accent = fact.use_custom_accent,
		accent_r = fact.accent_r,
		accent_g = fact.accent_g,
		accent_b = fact.accent_b,
		use_custom_tint = fact.use_custom_tint,
		tint_r = fact.tint_r,
		tint_g = fact.tint_g,
		tint_b = fact.tint_b,
		tint_intensity = fact.tint_intensity,
		corner_override = fact.corner_override,
		blur_enabled = fact.blur_enabled,
		blur_intensity = fact.blur_intensity,
		blur_noise = fact.blur_noise,
		blur_saturation = fact.blur_saturation,
		blur_frost = fact.blur_frost,
		refraction_intensity = fact.refraction_intensity,
		clock_24h = fact.clock_24h,
	})
end

on("fact:skin", save_settings)
on("fact:pinned", save_settings)
on("fact:light_mode", save_settings)
on("fact:use_custom_accent", save_settings)
on("fact:accent_r", save_settings)
on("fact:accent_g", save_settings)
on("fact:accent_b", save_settings)
on("fact:use_custom_tint", save_settings)
on("fact:tint_r", save_settings)
on("fact:tint_g", save_settings)
on("fact:tint_b", save_settings)
on("fact:tint_intensity", save_settings)
on("fact:corner_override", save_settings)
on("fact:blur_enabled", save_settings)
on("fact:blur_intensity", save_settings)
on("fact:blur_noise", save_settings)
on("fact:blur_saturation", save_settings)
on("fact:blur_frost", save_settings)
on("fact:refraction_intensity", save_settings)
on("fact:clock_24h", save_settings)

---------------------------------------------------------------------------
-- Calendar, Weather & Reminders (Clock popover)
---------------------------------------------------------------------------

local WEATHER_SCRIPT = "scripts/weather.py"
local REMINDERS_FILE = "reminders.json"

local MONTH_NAMES = {
	"January", "February", "March", "April", "May", "June",
	"July", "August", "September", "October", "November", "December",
}
local MONTH_SHORT = {
	"JAN", "FEB", "MAR", "APR", "MAY", "JUN",
	"JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
}
local WEEKDAY_NAMES = {
	"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
}

local function is_leap(y: number): boolean
	return (y % 4 == 0 and y % 100 ~= 0) or (y % 400 == 0)
end

local function days_in_month(y: number, m: number): number
	local tbl = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
	if m == 2 and is_leap(y) then
		return 29
	end
	return tbl[m] or 30
end

-- Sakamoto's algorithm: returns 0 = Sunday .. 6 = Saturday.
local function weekday_of(y: number, m: number, d: number): number
	local t = { 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 }
	local yy = if m < 3 then y - 1 else y
	return (yy + math.floor(yy / 4) - math.floor(yy / 100) + math.floor(yy / 400) + t[m] + d) % 7
end

local function iso_date(y: number, m: number, d: number): string
	return string.format("%04d-%02d-%02d", y, m, d)
end

type Reminder = {
	id: string,
	time_lbl: string,
	title: string,
	done: boolean,
}

type CalCell = {
	y: number,
	m: number,
	d: number,
	iso: string,
}

local today_y, today_m, today_d = 2026, 1, 1
do
	local dt = os.date("*t")
	if type(dt) == "table" and type(dt.year) == "number" then
		today_y = dt.year
		today_m = dt.month
		today_d = dt.day
	end
end

local cal_view_y, cal_view_m = today_y, today_m
local cal_sel_y, cal_sel_m, cal_sel_d = today_y, today_m, today_d
local cal_cells: { CalCell } = {}
local reminders_by_date: { [string]: { Reminder } } = {}
local rem_seq = 0

do
	local raw_rem = sys.ask("files.read", REMINDERS_FILE, "json")
	if type(raw_rem) == "table" then
		for k, list in raw_rem do
			if type(k) == "string" and type(list) == "table" then
				local cleaned: { Reminder } = {}
				for _, item in list do
					if type(item) == "table" and type(item.title) == "string" and item.title ~= "" then
						rem_seq += 1
						table.insert(cleaned, {
							id = if type(item.id) == "string" and item.id ~= "" then item.id else ("r" .. tostring(rem_seq)),
							time_lbl = if type(item.time_lbl) == "string" and item.time_lbl ~= "" then item.time_lbl else "all day",
							title = item.title,
							done = item.done == true,
						})
					end
				end
				if #cleaned > 0 then
					reminders_by_date[k] = cleaned
				end
			end
		end
	end
end

local function save_reminders()
	pcall(sys.call, "files.write", REMINDERS_FILE, reminders_by_date)
end

local function publish_reminders()
	local iso = iso_date(cal_sel_y, cal_sel_m, cal_sel_d)
	local wd = weekday_of(cal_sel_y, cal_sel_m, cal_sel_d)
	text.cal_sel_title = (WEEKDAY_NAMES[wd + 1] or "") .. ", " .. (MONTH_NAMES[cal_sel_m] or "") .. " " .. tostring(cal_sel_d)

	local list = reminders_by_date[iso] or {}
	local rows = {}
	for i, r in list do
		if i > 24 then break end
		table.insert(rows, {
			key = r.id,
			time_lbl = r.time_lbl,
			title = r.title,
			done = r.done,
		})
	end
	model.cal_rems = rows
	fact.cal_rem_n = #rows
	if #rows == 0 then
		text.cal_rem_sub = "No reminders"
	elseif #rows == 1 then
		text.cal_rem_sub = "1 reminder"
	else
		text.cal_rem_sub = tostring(#rows) .. " reminders"
	end
end

local function publish_calendar()
	text.cal_today_md = (MONTH_SHORT[today_m] or "") .. " " .. tostring(today_d)
	text.cal_month_label = (MONTH_NAMES[cal_view_m] or "") .. " " .. tostring(cal_view_y)

	local first_wd = weekday_of(cal_view_y, cal_view_m, 1) -- 0=Sun..6=Sat
	local dim = days_in_month(cal_view_y, cal_view_m)
	local prev_y = if cal_view_m == 1 then cal_view_y - 1 else cal_view_y
	local prev_m = if cal_view_m == 1 then 12 else cal_view_m - 1
	local prev_dim = days_in_month(prev_y, prev_m)
	local next_y = if cal_view_m == 12 then cal_view_y + 1 else cal_view_y
	local next_m = if cal_view_m == 12 then 1 else cal_view_m + 1

	local rows = {}
	cal_cells = {}
	local today_iso = iso_date(today_y, today_m, today_d)
	local sel_iso = iso_date(cal_sel_y, cal_sel_m, cal_sel_d)

	for idx = 0, 41 do
		local cy, cm, cd: number, number, number
		local in_m = false
		if idx < first_wd then
			cy = prev_y
			cm = prev_m
			cd = prev_dim - first_wd + idx + 1
		elseif idx < first_wd + dim then
			cy = cal_view_y
			cm = cal_view_m
			cd = idx - first_wd + 1
			in_m = true
		else
			cy = next_y
			cm = next_m
			cd = idx - (first_wd + dim) + 1
		end
		local iso = iso_date(cy, cm, cd)
		local rems = reminders_by_date[iso]
		table.insert(cal_cells, { y = cy, m = cm, d = cd, iso = iso })
		table.insert(rows, {
			key = "d" .. tostring(idx),
			label = tostring(cd),
			iso = iso,
			in_month = in_m,
			today = (iso == today_iso),
			selected = (iso == sel_iso),
			has_rem = (rems ~= nil and #rems > 0),
		})
	end
	model.cal_days = rows
	publish_reminders()
end

local function parse_reminder_text(raw: string): (string, string)
	local s = string.match(raw or "", "^%s*(.-)%s*$") or ""
	if s == "" then
		return "all day", ""
	end
	-- Match leading 12h or 24h time like "3:30pm Call mom", "3:30 PM Call mom", "9am Standup", "14:00 Dentist"
	local hh, mm, ap, rest = string.match(s, "^(%d%d?):(%d%d)%s*([aApP][mM])%s+(.+)$")
	if hh and mm and ap and rest then
		return hh .. ":" .. mm .. string.lower(ap), rest
	end
	local h2, ap2, rest2 = string.match(s, "^(%d%d?)%s*([aApP][mM])%s+(.+)$")
	if h2 and ap2 and rest2 then
		return h2 .. string.lower(ap2), rest2
	end
	local h24, m24, rest3 = string.match(s, "^(%d%d?):(%d%d)%s+(.+)$")
	if h24 and m24 and rest3 then
		return h24 .. ":" .. m24, rest3
	end
	return "all day", s
end

local function apply_weather_payload(res: any)
	if type(res) ~= "table" or res.ok ~= true then
		if type(res) == "table" and res.error == "city_not_found" then
			text.wx_cond = "City not found"
		elseif text.wx_temp == "—" then
			text.wx_cond = "Weather offline"
		end
		return
	end
	text.wx_temp = tostring(res.temp or "—")
	text.wx_cond = tostring(res.condition or "")
	local city_lbl = tostring(res.city or "")
	text.wx_city = if city_lbl ~= "" then city_lbl else "Set location"
	if not fact.wx_editing then
		text.wx_city_input = tostring(res.city_pref or "")
	end
	fact.wx_icon = tonumber(res.icon) or 0
	local days = {}
	if type(res.days) == "table" then
		for i, d in res.days do
			if i > 7 then break end
			if type(d) == "table" then
				table.insert(days, {
					key = "wx" .. tostring(i),
					dow = tostring(d.dow or ""),
					icon = tonumber(d.icon) or 0,
					hi = tostring(d.hi or ""),
					lo = tostring(d.lo or ""),
				})
			end
		end
	end
	model.wx_days = days
	fact.wx_days_n = #days
end

local function load_weather(force: boolean?)
	local argv = { WEATHER_SCRIPT, "fetch" }
	if force then
		table.insert(argv, "--force")
	end
	run("python3", argv, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok then
				apply_weather_payload(res)
				return
			end
		end
		if text.wx_temp == "—" then
			text.wx_cond = "Weather offline"
		end
	end)
end

on("data:service:now", function(d)
	if type(d) == "table" and type(d.year) == "number" and type(d.month) == "number" and type(d.day) == "number" then
		if d.year ~= today_y or d.month ~= today_m or d.day ~= today_d then
			local was_on_today = (cal_sel_y == today_y and cal_sel_m == today_m and cal_sel_d == today_d)
			today_y, today_m, today_d = d.year, d.month, d.day
			if was_on_today then
				cal_view_y, cal_view_m = today_y, today_m
				cal_sel_y, cal_sel_m, cal_sel_d = today_y, today_m, today_d
			end
			publish_calendar()
		end
	end
end)

on("cal_toggle", function(s)
	local scr = arg(s, "s")
	moving()
	if fact.cc_open and fact.cc_page == "calendar" and fact.cc_screen == scr then
		fact.cc_open = false
		cc_closed()
		return
	end
	picker_close()
	fact.toolbar_open = false
	fact.cc_page = "calendar"
	fact.cc_screen = scr
	fact.cc_open = true
	publish_calendar()
	load_weather(false)
end)

on("cal_prev_month", function()
	if cal_view_m == 1 then
		cal_view_y -= 1
		cal_view_m = 12
	else
		cal_view_m -= 1
	end
	publish_calendar()
end)

on("cal_next_month", function()
	if cal_view_m == 12 then
		cal_view_y += 1
		cal_view_m = 1
	else
		cal_view_m += 1
	end
	publish_calendar()
end)

on("cal_today", function()
	cal_view_y, cal_view_m = today_y, today_m
	cal_sel_y, cal_sel_m, cal_sel_d = today_y, today_m, today_d
	publish_calendar()
end)

on("cal_pick_day", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local cell = cal_cells[i + 1]
	if not cell then return end
	cal_sel_y, cal_sel_m, cal_sel_d = cell.y, cell.m, cell.d
	cal_view_y, cal_view_m = cell.y, cell.m
	publish_calendar()
end)

on("cal_rem_add", function()
	local time_lbl, title = parse_reminder_text(text.cal_rem_input or "")
	if title == "" then return end
	local iso = iso_date(cal_sel_y, cal_sel_m, cal_sel_d)
	local list = reminders_by_date[iso]
	if not list then
		list = {}
		reminders_by_date[iso] = list
	end
	rem_seq += 1
	table.insert(list, {
		id = "r" .. tostring(os.time()) .. "_" .. tostring(rem_seq),
		time_lbl = time_lbl,
		title = title,
		done = false,
	})
	text.cal_rem_input = ""
	save_reminders()
	publish_calendar()
end)

on("cal_rem_toggle", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local iso = iso_date(cal_sel_y, cal_sel_m, cal_sel_d)
	local list = reminders_by_date[iso]
	if not list or not list[i + 1] then return end
	list[i + 1].done = not list[i + 1].done
	save_reminders()
	publish_reminders()
end)

on("cal_rem_delete", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local iso = iso_date(cal_sel_y, cal_sel_m, cal_sel_d)
	local list = reminders_by_date[iso]
	if not list or not list[i + 1] then return end
	table.remove(list, i + 1)
	if #list == 0 then
		reminders_by_date[iso] = nil
	end
	save_reminders()
	publish_calendar()
end)

on("wx_toggle_unit", function()
	run("python3", { WEATHER_SCRIPT, "toggle-unit" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok then
				apply_weather_payload(res)
			end
		end
	end)
end)

on("wx_refresh", function()
	text.wx_cond = "Refreshing…"
	load_weather(true)
end)

on("wx_set_city", function()
	local raw = string.match(text.wx_city_input or "", "^%s*(.-)%s*$") or ""
	fact.wx_editing = false
	text.wx_cond = if raw == "" then "Detecting…" else "Updating…"
	run("python3", { WEATHER_SCRIPT, "set-city", raw }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok then
				apply_weather_payload(res)
			end
		end
	end)
end)

on("wx_auto_city", function()
	fact.wx_editing = false
	text.wx_city_input = ""
	text.wx_cond = "Detecting…"
	run("python3", { WEATHER_SCRIPT, "set-city", "" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok then
				apply_weather_payload(res)
			end
		end
	end)
end)

publish_calendar()
load_weather(false)
every(1800000, function()
	load_weather(false)
end)

---------------------------------------------------------------------------
-- Start
---------------------------------------------------------------------------

-- Monitors come and go: when their names change, the Workspaces and the
-- brightness are handed to the right copies again.
local last_screens = ""
local function check_screens()
	local names = {}
	for i = 0, MAX_SCREENS - 1 do
		table.insert(names, screen_name(i) or "")
	end
	local now = table.concat(names, ",")
	if now ~= last_screens then
		last_screens = now
		publish_workspaces()
		publish_brightness()
	end
end

on("shown", check_screens)
every(2000, check_screens)
subscribe()
