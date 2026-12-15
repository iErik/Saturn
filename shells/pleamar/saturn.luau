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

-- How long the Control Center's glass takes to grow, shrink or change page
-- (glass.plm: `grow` ~220 ms, `panel_h` ~170 ms).
local GROW_MS = 310
local RESIZE_MS = 260

-- What closing the Control Center does (defined with its handlers, below).
local cc_closed: () -> ()
-- Closing the colour picker (defined with it, below).
local picker_close: () -> ()
-- What closing the Launcher does (defined with it, below).
local ln_closed: () -> ()

-- `cc_moving` holds the glass's screenshots while the Control Center grows,
-- shrinks, changes page or resizes (saturn.plm); each move extends it.
-- Take an early peek near the end of the motion so tall pages get fresh
-- backdrop fast, plus one settled peek once the spring rests in case
-- Pleamar's unmix check (`backdrop_check.wgsl`) refused the mid-motion frame.
local PEEK_AT_MS, PEEK_MS = 235, 80
local RESIZE_PEEK_AT_MS = 185
local moving_token = 0
local moving_until = 0
local backdrop = { peek = 0, scene = 0, sig = "" }

local function peek_backdrop(ms: number)
	if not (fact.cc_open or fact.toolbar_open or fact.notif_open) then
		return
	end
	backdrop.peek += 1
	local pt = backdrop.peek
	fact.cc_peek = true
	after(ms, function()
		if pt == backdrop.peek then
			fact.cc_peek = false
		end
	end)
end

-- While a panel is open, `lens hold` cancels Pleamar's damage watch so hover
-- animations cannot flicker the glass. Refresh the backdrop once the
-- Compositor's workspace/window transition has settled (~340 ms).
local function schedule_backdrop_refresh()
	backdrop.scene += 1
	local st = backdrop.scene
	after(340, function()
		if st == backdrop.scene and not fact.cc_moving then
			peek_backdrop(160)
		end
	end)
end

local function moving(fast: boolean?)
	local now = os.clock()
	local quick = fast == true and now >= moving_until
	local peek_at = if quick then RESIZE_PEEK_AT_MS else PEEK_AT_MS
	local dur = if quick then RESIZE_MS else GROW_MS
	local end_at = now + dur / 1000
	if end_at > moving_until then
		moving_until = end_at
	end
	moving_token += 1
	backdrop.peek += 1
	local token = moving_token
	fact.cc_moving = true
	fact.cc_peek = false
	-- One screenshot near the end of the motion, if it leaves something
	-- open (saturn.plm, `cc_peek`).
	after(peek_at, function()
		if token == moving_token then
			peek_backdrop(PEEK_MS)
		end
	end)
	after(dur, function()
		if token == moving_token then
			fact.cc_moving = false
		end
	end)
	-- Backup capture once the glass is stationary so `backdrop_check.wgsl`
	-- cannot leave a stale backdrop if the mid-motion capture was refused.
	after(dur + 90, function()
		if token == moving_token and not fact.cc_moving then
			peek_backdrop(160)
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
local outputs = {} -- the last list saturnctl sent, protocol objects
local workspaces = {} -- the same, for Workspaces
local windows = {} -- the same, for Windows
local battery_present = false

sys.watch("battery", function(b)
	local p = type(b) == "table" and b.present == true
	if p ~= battery_present then
		battery_present = p
		if publish_workspaces then
			publish_workspaces()
		end
	end
end)

---------------------------------------------------------------------------
-- The dock: the apps with Windows on each monitor's active Workspace
---------------------------------------------------------------------------

local MAX_DOCK = 24
local GENERIC_ICON = "application-x-executable"

-- An app id (lower case) -> its icon, from the `.desktop` entries: by the
-- entry's file name (`org.gnome.Nautilus`, which is the app id its Windows
-- give), by the last part of it (`nautilus`), and by its StartupWMClass.
local app_icons: { [string]: string } = {}
local app_names: { [string]: string } = {}

-- The apps as the service lists them, for the Launcher; `apps_changed` tells
-- it they changed.
local all_apps: { any } = {}
local apps_changed: () -> ()

sys.watch("apps", function(list)
	all_apps = list or {}
	if apps_changed then
		apps_changed()
	end
	local icons = {}
	local names = {}
	for _, app in list or {} do
		local icon = app.icon
		local nice = app.local_name
		if type(nice) ~= "string" or nice == "" then
			nice = app.name
		end
		local id = string.lower(app.id or "")
		local short = string.match(id, "([^%.]+)$") or id
		local wm = string.lower(app.wmclass or "")
		if type(icon) == "string" and icon ~= "" then
			for _, key in { short, wm, id } do
				if key ~= "" then
					icons[key] = icon
				end
			end
		end
		if type(nice) == "string" and nice ~= "" then
			for _, key in { short, wm, id } do
				if key ~= "" then
					names[key] = nice
				end
			end
		end
	end
	app_icons = icons
	app_names = names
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
local function publish_dock(by_name: { [string]: number }): ({ number }, string)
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
	local sig = {}
	for _, r in rows do
		counts[r.scr + 1] += 1
		table.insert(sig, tostring(r.scr) .. ":" .. tostring(r.id) .. ":" .. tostring(r.column) .. ":" .. tostring(r.row) .. (if r.focused then "*" else ""))
	end
	if has_settings_win then
		table.insert(sig, "s" .. (if settings_is_focused then "*" else ""))
	end
	return counts, table.concat(sig, ",")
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
	-- the active one, which its indicator glides to, how many dock icons, and
	-- whether any Window on its active Workspace overlaps the pill / notif pill.
	local docks, dock_sig = publish_dock(by_name)
	local strips = {}
	for i = 1, MAX_SCREENS do
		strips[i] = {
			n = 0,
			active = -1,
			dock_n = docks[i],
			out_w = 0,
			bar_obstructed = false,
			notif_obstructed = false,
		}
	end
	local ws_sig = {}
	local active_ws: { [string]: number } = {}
	for _, row in rows do
		local strip = strips[row.scr + 1]
		if strip then
			if row.active then
				strip.active = strip.n
				active_ws[row.id] = row.scr
				table.insert(ws_sig, tostring(row.scr) .. ":" .. tostring(row.id))
			end
			strip.n += 1
		end
	end

	-- Intelligent auto-hide: test every Window on each monitor's active
	-- Workspace (regardless of focus) against the Control Bar and Notification
	-- Pill screen bounds on that monitor.
	local output_size: { [number]: { w: number, h: number } } = {}
	for _, o in outputs do
		local scr = by_name[o.name]
		local ow = tonumber(o.width) or 0
		local oh = tonumber(o.height) or 0
		if scr ~= nil and ow > 0 and oh > 0 then
			output_size[scr] = { w = ow, h = oh }
		end
	end

	local bar_rects: { [number]: { l: number, r: number, t: number, b: number } } = {}
	local notif_rects: { [number]: { l: number, r: number, t: number, b: number } } = {}
	local np_n = tonumber(fact.notif_active_n) or 0
	local np_w = if np_n >= 10 then 86 elseif np_n > 0 then 78 else 48
	local bat_w = if battery_present then 72 else 0
	local is_top = (fact.bar_edge == "top")
	local align = fact.bar_align
	local w_mode = fact.bar_width_mode
	local w_pct = math.clamp(tonumber(fact.bar_width_pct) or 60, 10, 100)
	local w_px = math.clamp(tonumber(fact.bar_width_px) or 720, 360, 2560)
	local edge_gap = math.clamp(tonumber(fact.bar_edge_gap) or 14, 0, 32)
	local np_gap = if is_top then 14 else edge_gap
	for i = 1, MAX_SCREENS do
		local scr = i - 1
		local sz = output_size[scr]
		if sz then
			local strip = strips[i]
			strip.out_w = sz.w
			local ws_w = math.max(strip.n, 1) * 22
			local side_l = 145 + ws_w
			local side_r = 100 + bat_w + 84
			local dock_wf = strip.dock_n * 40
			local dock_k = if strip.dock_n > 0 then 1 else 0
			local pad_l = 25
			local pad_r = 40 * dock_k
			local content_w = side_l + pad_l + dock_wf + pad_r + side_r
			local left_lim = edge_gap
			local right_lim = if is_top
				then math.max(sz.w - edge_gap, left_lim + 360)
				else math.max(sz.w - edge_gap - 10 - np_w, left_lim + 360)
			local max_w = math.max(right_lim - left_lim, content_w)
			local raw_w = if w_mode == "percent" then (sz.w * w_pct / 100)
				elseif w_mode == "pixels" then w_px
				elseif w_mode == "full" then max_w
				else content_w
			local pill_w = math.clamp(raw_w, content_w, max_w)
			local cx_min = left_lim + pill_w / 2
			local cx_max = math.max(cx_min, right_lim - pill_w / 2)
			local cx_fit = sz.w / 2 + ((side_r + pad_r) - (side_l + pad_l)) / 2 * dock_k
			local cx_mid = if w_mode == "fit" then math.clamp(cx_fit, cx_min, cx_max) else math.clamp(sz.w / 2, cx_min, cx_max)
			local cx = if align == "left" then cx_min elseif align == "right" then cx_max else cx_mid
			local bar_t = if is_top then 0 else (sz.h - edge_gap - 44)
			local bar_b = if is_top then (edge_gap + 44) else sz.h
			local notif_t = sz.h - np_gap - 44 -- Notification Pill stays bottom-right
			bar_rects[scr] = { l = cx - pill_w / 2 - 4, r = cx + pill_w / 2 + 4, t = bar_t, b = bar_b }
			notif_rects[scr] = { l = sz.w - np_gap - np_w - 4, r = sz.w, t = notif_t, b = sz.h }
		end
	end

	for _, win in windows do
		local scr = active_ws[win.workspace_id or ""]
		if scr == nil then
			continue
		end
		local strip = strips[scr + 1]
		if not strip then
			continue
		end
		if win.is_fullscreen == true then
			strip.bar_obstructed = true
			strip.notif_obstructed = true
		elseif win.has_geometry == true then
			local wx = tonumber(win.x) or 0
			local wy = tonumber(win.y) or 0
			local ww = tonumber(win.width) or 0
			local wh = tonumber(win.height) or 0
			if ww > 0 and wh > 0 then
				local br = bar_rects[scr]
				if br and wx < br.r and (wx + ww) > br.l and wy < br.b and (wy + wh) > br.t then
					strip.bar_obstructed = true
				end
				local nr = notif_rects[scr]
				if nr and wx < nr.r and (wx + ww) > nr.l and wy < nr.b and (wy + wh) > nr.t then
					strip.notif_obstructed = true
				end
			end
		else
			-- Tiled windows on compositors without viewport coordinates (niri)
			-- fill the usable column height down to the bottom outer gap.
			strip.bar_obstructed = true
			strip.notif_obstructed = true
		end
	end

	model.strip = strips

	-- Refresh the held backdrop when an active Workspace or its Window layout
	-- changes (ignoring title-only updates and empty pre-state publishes).
	local sig = table.concat(ws_sig, ",") .. "|" .. dock_sig
	if #ws_sig > 0 then
		if backdrop.sig ~= "" and sig ~= backdrop.sig then
			schedule_backdrop_refresh()
		end
		backdrop.sig = sig
	end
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
		outputs = msg.data.outputs or {}
		workspaces = msg.data.workspaces or {}
		windows = msg.data.windows or {}
		publish_workspaces()
	elseif msg.event == "outputs.changed" then
		outputs = msg.data or {}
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
	outputs = {}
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
	ln_closed()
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
	-- except for the clipboard and emoji pages, which open above the toolbar.
	if open and fact.toolbar_open and fact.cc_page ~= "clipboard" and fact.cc_page ~= "emoji" then
		fact.toolbar_open = false
	end
	if open then
		picker_close()
		if fact.notif_open then
			fact.notif_open = false
		end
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
local function picker_toggle()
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
end
on("picker_toggle", picker_toggle)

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
	if open and fact.notif_open then
		fact.notif_open = false
	end
	moving()
	-- The colour picker stands on it.
	if not open then
		picker_close()
	end
	-- Opening it closes the Control Center; closing it closes the clipboard
	-- or emoji page that stands on it.
	if fact.cc_open and (open or fact.cc_page == "clipboard" or fact.cc_page == "emoji") then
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

-- Told whenever the list changes (the Launcher shows it too), and the list.
local clips_changed: () -> ()
local clip_rows: { any } = {}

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
		clip_rows = rows
		fact.clip_n = #rows
		if clips_changed then
			clips_changed()
		end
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
						if clips_changed then
							clips_changed()
						end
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

local function open_pinboard()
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
end
on("pinboard_open", open_pinboard)

-- Saturn Settings: focuses the open Settings Window via saturnctl if one is
-- already running, otherwise launches it detached from the Shell.
local SETTINGS_SCRIPT = "scripts/settings.sh"
local SETTINGS_APP_ID = "saturn.settings"

local function open_settings()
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
end
on("settings_open", open_settings)

-- Screenshot tool: closes the Toolbar / Control Center, then launches Snap on
-- the clicked monitor after a short delay so the collapsing Toolbar is not
-- captured in the screenshot.
local SNAP_SCRIPT = "scripts/snap.sh"

local function open_snap(scr: number)
	moving()
	picker_close()
	if fact.cc_open then
		fact.cc_open = false
		cc_closed()
	end
	fact.toolbar_open = false
	local out_name = screen_name(scr) or ""
	run("sh", { SNAP_SCRIPT, out_name, "340" }, nil, { output = false })
end
on("snap_open", function(s)
	open_snap(arg(s, "s"))
end)

---------------------------------------------------------------------------
-- The emoji selector
---------------------------------------------------------------------------

-- emoji.luau (scripts/gen_emoji.py): `groups`, the categories' names, and
-- `list`, every emoji as { emoji, name, keywords, group (from 1) }.
local EMOJI = require("emoji")
local MAX_EMOJI = 400

-- What a search looks in, by emoji: its name and keywords, punctuation as
-- spaces ("flag: japan", "+1"), with a space in front of every word.
local EMOJI_WORDS = table.create(#EMOJI.list)
for i, e in EMOJI.list do
	EMOJI_WORDS[i] = " " .. string.gsub(e[2] .. " " .. e[3], "%p", " ")
end

local function emoji_row(e)
	return { key = e[1], ch = e[1], name = e[2] }
end

-- The status line: the emoji under the pointer, else what the grid shows.
local emoji_shown: { any } = {}
local emoji_default_status = ""
local function emoji_status()
	local h = emoji_shown[fact.emoji_hov + 1]
	text.emoji_status = if h then h[2] else emoji_default_status
end

local function emoji_show(rows: { any }, status: string)
	emoji_shown = rows
	emoji_default_status = status
	local out = table.create(#rows)
	for i, e in rows do
		out[i] = emoji_row(e)
	end
	model.emojis = out
	fact.emoji_n = #rows
	fact.emoji_hov = -1
	fact.emoji_gen += 1
	emoji_status()
end

local function emoji_category()
	local g = fact.emoji_cat + 1
	local rows = {}
	for _, e in EMOJI.list do
		if e[4] == g and #rows < MAX_EMOJI then
			table.insert(rows, e)
		end
	end
	emoji_show(rows, EMOJI.groups[g] or "")
end

-- Every word of the search must start a word of the emoji's name or
-- keywords ("cat" finds the cats, not "communication"). Those whose name
-- starts with the search come first, then those with a word of the name
-- starting with it, then the rest, each in Unicode's order.
local function emoji_matches(q: string, max: number): { any }
	local words = string.split((string.gsub(q, "%p", " ")), " ")
	local ranked = { {}, {}, {} }
	for i, e in EMOJI.list do
		local name, all = e[2], EMOJI_WORDS[i]
		local ok = true
		for _, w in words do
			if w ~= "" and not string.find(all, " " .. w, 1, true) then
				ok = false
				break
			end
		end
		if ok then
			local rank = if string.sub(name, 1, #q) == q
				then 1
				elseif string.find(" " .. name, " " .. words[1], 1, true) then 2
				else 3
			table.insert(ranked[rank], e)
		end
	end
	local rows = {}
	for _, list in ranked do
		for _, e in list do
			if #rows >= max then
				break
			end
			table.insert(rows, e)
		end
	end
	return rows
end

local function emoji_search()
	local q = string.lower(string.match(text.emoji_q or "", "^%s*(.-)%s*$") or "")
	fact.emoji_searching = q ~= ""
	if q == "" then
		emoji_category()
		return
	end
	local rows = emoji_matches(q, MAX_EMOJI)
	local n = #rows
	emoji_show(rows, if n == 0 then "" elseif n == 1 then "1 emoji" else `{n} emoji`)
end

on("text:emoji_q", function()
	emoji_search()
end)

on("fact:emoji_hov", function()
	emoji_status()
end)

-- The emoji tool: opens the emoji page above the toolbar on this monitor,
-- with an empty search to type into, or closes it.
on("emoji_toggle", function(s)
	local scr = arg(s, "s")
	moving()
	if fact.cc_open and fact.cc_page == "emoji" and fact.cc_screen == scr then
		fact.cc_open = false
		cc_closed()
		return
	end
	picker_close()
	text.emoji_q = ""
	emoji_search()
	fact.cc_page = "emoji"
	fact.cc_screen = scr
	fact.cc_open = true
	-- Once the field is shown (it is only while the page is open).
	after(60, function()
		if fact.cc_open and fact.cc_page == "emoji" then
			focus("emoji_q")
		end
	end)
end)

on("emoji_cat_pick", function(i)
	fact.emoji_cat = math.clamp(arg(i, "i"), 0, #EMOJI.groups - 1)
	text.emoji_q = ""
	emoji_search()
end)

on("emoji_clear", function()
	text.emoji_q = ""
	emoji_search()
	focus("emoji_q")
end)

-- An emoji: copy it, and close the panel and the toolbar.
local function emoji_copy(e)
	if not e then
		return
	end
	run("wl-copy", { e[1] }, nil, { output = false })
	moving()
	fact.cc_open = false
	cc_closed()
	fact.toolbar_open = false
end

on("emoji_pick", function(i)
	emoji_copy(emoji_shown[arg(i, "i") + 1])
end)

-- Enter in the search: the first one shown.
on("emoji_first", function()
	emoji_copy(emoji_shown[1])
end)

-- Escape: clears the search, or closes the panel when there is none.
on("emoji_escape", function()
	if fact.emoji_searching then
		text.emoji_q = ""
		emoji_search()
		return
	end
	moving()
	fact.cc_open = false
	cc_closed()
	fact.toolbar_open = false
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
if type(saved.notif_dnd) == "boolean" then
	fact.notif_dnd = saved.notif_dnd
end
if type(saved.intelligent_autohide) == "boolean" then
	fact.intelligent_autohide = saved.intelligent_autohide
end
if saved.bar_edge == "bottom" or saved.bar_edge == "top" then
	fact.bar_edge = saved.bar_edge
end
if saved.bar_align == "left" or saved.bar_align == "center" or saved.bar_align == "right" then
	fact.bar_align = saved.bar_align
end
if saved.bar_width_mode == "fit" or saved.bar_width_mode == "percent" or saved.bar_width_mode == "pixels" or saved.bar_width_mode == "full" then
	fact.bar_width_mode = saved.bar_width_mode
end
if type(saved.bar_width_pct) == "number" then
	fact.bar_width_pct = math.clamp(saved.bar_width_pct, 10, 100)
end
if type(saved.bar_width_px) == "number" then
	fact.bar_width_px = math.clamp(saved.bar_width_px, 360, 2560)
end
if type(saved.bar_edge_gap) == "number" then
	fact.bar_edge_gap = math.clamp(saved.bar_edge_gap, 0, 32)
end
if type(saved.bar_window_gap) == "number" then
	fact.bar_window_gap = math.clamp(saved.bar_window_gap, 0, 32)
end

local function save_settings()
	sys.call("files.write", SETTINGS, {
		skin = fact.skin,
		pinned = fact.pinned,
		intelligent_autohide = fact.intelligent_autohide,
		bar_edge = fact.bar_edge,
		bar_align = fact.bar_align,
		bar_width_mode = fact.bar_width_mode,
		bar_width_pct = fact.bar_width_pct,
		bar_width_px = fact.bar_width_px,
		bar_edge_gap = fact.bar_edge_gap,
		bar_window_gap = fact.bar_window_gap,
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
		notif_dnd = fact.notif_dnd,
	})
end

on("fact:skin", save_settings)
on("fact:pinned", save_settings)
on("fact:intelligent_autohide", save_settings)
on("fact:bar_edge", function()
	save_settings()
	moving(true)
	publish_workspaces()
end)
on("fact:bar_align", function()
	save_settings()
	moving(true)
	publish_workspaces()
end)
on("fact:bar_width_mode", function()
	save_settings()
	moving(true)
	publish_workspaces()
end)
on("fact:bar_width_pct", function()
	save_settings()
	moving(true)
	publish_workspaces()
end)
on("fact:bar_width_px", function()
	save_settings()
	moving(true)
	publish_workspaces()
end)
on("fact:bar_edge_gap", function()
	save_settings()
	moving(true)
	publish_workspaces()
end)
on("fact:bar_window_gap", function()
	save_settings()
	publish_workspaces()
end)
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
on("fact:notif_dnd", save_settings)

---------------------------------------------------------------------------
-- The Launcher (launcher.luau)
---------------------------------------------------------------------------

local launcher = require("launcher")({
	apps = function()
		return all_apps
	end,
	app_names = function()
		return app_names
	end,
	workspaces = function()
		return workspaces
	end,
	windows = function()
		return windows
	end,
	clips = function()
		return clip_rows
	end,
	icon_for = icon_for,
	arg = arg,
	generic_icon = GENERIC_ICON,
	emoji = EMOJI,
	emoji_matches = emoji_matches,
	load_clips = load_clips,
	clip_script = CLIP_SCRIPT,
	moving = moving,
	cc_closed = cc_closed,
	grow_ms = GROW_MS,
	open_settings = open_settings,
	save_settings = save_settings,
	open_snap = open_snap,
	picker_toggle = picker_toggle,
	picker_close = picker_close,
	open_pinboard = open_pinboard,
})
ln_closed = launcher.closed
clips_changed = launcher.clips_changed
apps_changed = launcher.apps_changed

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
-- Notifications: D-Bus receiver, chronological run-length grouping, toasts,
-- Do Not Disturb, and cross-session persistent history.
---------------------------------------------------------------------------

local NOTIF_FILE = "notifications.json"
local NOTIF_MAX_HISTORY = 100
local NOTIF_MAX_AGE_SECS = 7 * 86400
local NOTIF_TOAST_MS = 5000
local NOTIF_MAX_TOASTS = 3
local NOTIF_MAX_GROUPS = 24
local NOTIF_MAX_ITEMS = 16
local NOTIF_GROUP_GAP = 8
local NOTIF_TOAST_GAP = 10
local NOTIF_HEADER_H = 42
local NOTIF_COMPACT_H = 62

local MONTH_TITLE = {
	"Jan", "Feb", "Mar", "Apr", "May", "Jun",
	"Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
}

type NotifAction = { key: string, label: string }
type NotifRecord = {
	uid: string,
	dbus_id: number?,
	app: string,
	app_key: string,
	app_icon: string,
	thumb: string,
	has_thumb: boolean,
	title: string,
	body: string,
	urgency: number,
	time: number,
	actions: { NotifAction },
	has_default: boolean,
	seen: boolean,
}
type NotifGroupView = {
	key: string,
	items: { NotifRecord },
}

local notif_active: { NotifRecord } = {}
local notif_history: { NotifRecord } = {}
local notif_seq = 0
local notif_known_dbus: { [number]: NotifRecord } = {}
local notif_suppressed_dbus: { [number]: boolean } = {}
local notif_collapsed: { [string]: boolean } = {}
local notif_expanded: { [string]: boolean } = {}
local notif_current_groups: { NotifGroupView } = {}

local toast_queue: { string } = {} -- uids, newest first
local toast_remaining_ms: { [string]: number } = {}
local toast_hovered = false
local notif_cfg_max_history = NOTIF_MAX_HISTORY
local notif_cfg_max_age_days = 7
local notif_cfg_toast_ms = NOTIF_TOAST_MS

local function notif_next_uid(prefix: string, ts: number): string
	notif_seq += 1
	return string.format("%s_%d_%d", prefix, ts, notif_seq)
end

local function notif_trim_str(s: any): string
	if type(s) ~= "string" then
		return ""
	end
	return (string.match(s, "^%s*(.-)%s*$") or "")
end

local function notif_clean_body(s: any): string
	if type(s) ~= "string" then
		return ""
	end
	local t = string.gsub(s, "\r\n", "\n")
	t = string.gsub(t, "\r", "\n")
	return (string.match(t, "^%s*(.-)%s*$") or "")
end

local function notif_count_lines(s: string, chars_per_line: number, max_lines: number): number
	if s == "" then
		return 0
	end
	local lines = 0
	local start = 1
	local len = #s
	while start <= len do
		local nl = string.find(s, "\n", start, true)
		local seg_len = if nl then (nl - start) else (len - start + 1)
		local wrapped = math.max(1, math.ceil(seg_len / chars_per_line))
		lines += wrapped
		if lines >= max_lines then
			return max_lines
		end
		if not nl then
			break
		end
		start = nl + 1
	end
	return math.max(1, math.min(lines, max_lines))
end

local function notif_format_time(ts: number): string
	local now_ts = os.time()
	local now_t = os.date("*t", now_ts)
	local t = os.date("*t", if ts > 0 then ts else now_ts)
	if type(t) ~= "table" or type(now_t) ~= "table" then
		return ""
	end
	local clock_str: string
	if fact.clock_24h then
		clock_str = string.format("%02d:%02d", t.hour, t.min)
	else
		local h12 = t.hour % 12
		if h12 == 0 then
			h12 = 12
		end
		local ap = if t.hour >= 12 then "pm" else "am"
		clock_str = string.format("%d:%02d%s", h12, t.min, ap)
	end
	if t.year == now_t.year and t.month == now_t.month and t.day == now_t.day then
		return clock_str
	end
	local yest = os.date("*t", now_ts - 86400)
	if type(yest) == "table" and t.year == yest.year and t.month == yest.month and t.day == yest.day then
		return "Yesterday · " .. clock_str
	end
	local mname = MONTH_TITLE[t.month] or ""
	return string.format("%s %d · %s", mname, t.day, clock_str)
end

local function notif_resolve_app(raw_app: string, desktop: string): (string, string)
	local app = notif_trim_str(raw_app)
	local desk = notif_trim_str(desktop)
	if app == "" and desk ~= "" then
		local dl = string.lower(desk)
		local short = string.match(dl, "([^%.]+)$") or dl
		app = app_names[dl] or app_names[short] or (string.match(desk, "([^%.]+)$") or desk)
	end
	if app == "" then
		app = "Notification"
	end
	local key = string.lower(if desk ~= "" then desk else app)
	return app, key
end

local function notif_decode_path(raw: string): string
	local s = notif_trim_str(raw)
	if string.sub(s, 1, 7) == "file://" then
		s = string.sub(s, 8)
	end
	if string.sub(s, 1, 1) == "/" and string.find(s, "%%", 1, true) then
		s = string.gsub(s, "%%(%x%x)", function(hex)
			local n = tonumber(hex, 16)
			return if n then string.char(n) else ("%" .. hex)
		end)
	end
	return s
end

local function notif_resolve_icon(raw_icon: string, desktop: string, raw_app: string): string
	local ic = notif_decode_path(raw_icon)
	if ic ~= "" then
		return ic
	end
	for _, cand in { desktop, raw_app } do
		local c = string.lower(notif_trim_str(cand))
		if c ~= "" then
			local short = string.match(c, "([^%.]+)$") or c
			if app_icons[c] then
				return app_icons[c]
			end
			if app_icons[short] then
				return app_icons[short]
			end
		end
	end
	return ""
end

local function notif_parse_urgency(raw: any): number
	if raw == "critical" or raw == 2 then
		return 2
	end
	if raw == "low" or raw == 0 then
		return 0
	end
	return 1
end

local function resolve_focused_output(): (number, string)
	local by_name = screen_names()
	local ws_by_id: { [string]: any } = {}
	for _, w in workspaces do
		if type(w.id) == "string" then
			ws_by_id[w.id] = w
		end
	end
	for _, win in windows do
		if win.is_focused == true then
			local w = ws_by_id[win.workspace_id or ""]
			if w and type(w.output) == "string" and by_name[w.output] ~= nil then
				return by_name[w.output], w.output
			end
		end
	end
	for _, w in workspaces do
		if w.is_active == true and type(w.output) == "string" and by_name[w.output] ~= nil then
			return by_name[w.output], w.output
		end
	end
	local fallback = screen_name(0)
	if fallback then
		return 0, fallback
	end
	return 0, ""
end

local function notif_set_target_output(scr: number?)
	if scr ~= nil and scr >= 0 then
		local name = screen_name(scr)
		if name and name ~= "" then
			fact.notif_screen = scr
			text.notif_output = name
			return
		end
	end
	local fscr, fname = resolve_focused_output()
	fact.notif_screen = fscr
	if fname ~= "" then
		text.notif_output = fname
	end
end

local function notif_serialize_list(list: { NotifRecord }): { any }
	local out = {}
	for _, r in list do
		table.insert(out, {
			uid = r.uid,
			app = r.app,
			app_key = r.app_key,
			app_icon = r.app_icon,
			thumb = r.thumb,
			has_thumb = r.has_thumb,
			title = r.title,
			body = r.body,
			urgency = r.urgency,
			time = r.time,
			seen = r.seen,
		})
	end
	return out
end

local function notif_prune_records()
	local max_age = math.max(1, notif_cfg_max_age_days) * 86400
	local cutoff = os.time() - max_age
	local max_cap = math.max(10, notif_cfg_max_history)
	local function prune(list: { NotifRecord })
		local i = #list
		while i >= 1 do
			local r = list[i]
			if r.dbus_id == nil and r.time > 0 and r.time < cutoff then
				table.remove(list, i)
			end
			i -= 1
		end
		while #list > max_cap do
			table.remove(list)
		end
	end
	prune(notif_active)
	prune(notif_history)
end

local function notif_save()
	notif_prune_records()
	pcall(sys.call, "files.write", NOTIF_FILE, {
		version = 1,
		config = {
			max_history = notif_cfg_max_history,
			max_age_days = notif_cfg_max_age_days,
			toast_ms = notif_cfg_toast_ms,
		},
		active = notif_serialize_list(notif_active),
		history = notif_serialize_list(notif_history),
	})
end

local function notif_find_by_uid(list: { NotifRecord }, uid: string): (NotifRecord?, number?)
	for idx, r in list do
		if r.uid == uid then
			return r, idx
		end
	end
	return nil, nil
end

local function toast_remove_uid(uid: string)
	for i = #toast_queue, 1, -1 do
		if toast_queue[i] == uid then
			table.remove(toast_queue, i)
		end
	end
	toast_remaining_ms[uid] = nil
end

local function publish_toasts()
	local rows = {}
	local total_h = 0
	for i = #toast_queue, 1, -1 do
		local uid = toast_queue[i]
		local r = notif_find_by_uid(notif_active, uid)
		if not r then
			table.remove(toast_queue, i)
			toast_remaining_ms[uid] = nil
		end
	end
	for _, uid in toast_queue do
		if #rows >= NOTIF_MAX_TOASTS then
			break
		end
		local r = notif_find_by_uid(notif_active, uid)
		if r then
			local body_lines = notif_count_lines(r.body, 34, 2)
			local body_h = body_lines * 17
			local act_n = math.min(#r.actions, 3)
			local text_h = 18 + (if body_h > 0 then (3 + body_h) else 0)
			local content_h = math.max(if r.has_thumb then 42 else 28, text_h)
			local card_h = 34 + content_h + (if act_n > 0 then 38 else 0) + 12
			total_h += card_h + (if #rows > 0 then NOTIF_TOAST_GAP else 0)
			table.insert(rows, {
				key = r.uid,
				uid = r.uid,
				app_name = r.app,
				app_icon = r.app_icon,
				has_app_icon = r.app_icon ~= "",
				title = if r.title ~= "" then r.title else r.app,
				body = r.body,
				has_body = r.body ~= "",
				time_lbl = notif_format_time(r.time),
				thumb = r.thumb,
				has_thumb = r.has_thumb,
				urgency = r.urgency,
				act_n = act_n,
				act0 = if r.actions[1] then r.actions[1].label else "",
				act1 = if r.actions[2] then r.actions[2].label else "",
				act2 = if r.actions[3] then r.actions[3].label else "",
				card_h = card_h,
				body_h = body_h,
			})
		end
	end
	model.notif_toasts = rows
	fact.notif_toast_n = #rows
	fact.notif_toast_total_h = total_h
end

local function publish_notifications()
	-- Counts & unread badge
	local unread = 0
	for _, r in notif_active do
		if not r.seen then
			unread += 1
		end
	end
	fact.notif_active_n = #notif_active
	fact.notif_unread_n = unread
	fact.notif_history_n = #notif_history

	local source = if fact.notif_tab == "history" then notif_history else notif_active

	-- Chronological run-length grouping: strictly preserves arrival order while
	-- grouping consecutive notifications from the same app.
	local runs: { { app_key: string, app_name: string, app_icon: string, items: { NotifRecord } } } = {}
	for _, r in source do
		local last = runs[#runs]
		if last and last.app_key == r.app_key and #last.items < NOTIF_MAX_ITEMS then
			table.insert(last.items, r)
			if last.app_icon == "" and r.app_icon ~= "" then
				last.app_icon = r.app_icon
			end
		else
			if #runs >= NOTIF_MAX_GROUPS then
				break
			end
			table.insert(runs, {
				app_key = r.app_key,
				app_name = r.app,
				app_icon = r.app_icon,
				items = { r },
			})
		end
	end

	local group_rows = {}
	local group_views: { NotifGroupView } = {}
	local total_h = 0

	for _, run in runs do
		local anchor = run.items[#run.items]
		local gkey = (if fact.notif_tab == "history" then "h:" else "a:") .. anchor.uid
		local collapsed = notif_collapsed[gkey] == true
		local item_rows = {}
		local items_h = 0

		for _, r in run.items do
			local act_n = math.min(#r.actions, 3)
			local exp_override = notif_expanded[r.uid]
			local expanded = if exp_override ~= nil then exp_override else (act_n > 0)
			local can_expand = (r.body ~= "" or act_n > 0 or #r.title > 24)
			local time_lbl = notif_format_time(r.time)
			local title_str = if r.title ~= "" then r.title else r.app

			local body_h = 0
			local body_y = 44
			local row_h = NOTIF_COMPACT_H
			if expanded then
				local title_lines = notif_count_lines(title_str, 26, 2)
				local body_lines = notif_count_lines(r.body, 32, 6)
				body_h = body_lines * 17
				body_y = 25 + title_lines * 18 + 3
				local text_h = 15 + title_lines * 18 + (if body_h > 0 then (4 + body_h) else 0)
				local upper_h = math.max(if r.has_thumb then 44 else 32, text_h)
				row_h = 10 + upper_h + (if act_n > 0 then 38 else 0) + 10
			end

			if not collapsed then
				items_h += row_h
			end

			table.insert(item_rows, {
				key = r.uid,
				uid = r.uid,
				title = title_str,
				body = r.body,
				has_body = r.body ~= "",
				time_lbl = time_lbl,
				thumb = r.thumb,
				has_thumb = r.has_thumb,
				urgency = r.urgency,
				expanded = expanded,
				can_expand = can_expand,
				has_default = r.has_default and r.dbus_id ~= nil,
				act_n = act_n,
				act0 = if r.actions[1] then r.actions[1].label else "",
				act1 = if r.actions[2] then r.actions[2].label else "",
				act2 = if r.actions[3] then r.actions[3].label else "",
				row_h = row_h,
				body_h = body_h,
				body_y = body_y,
			})
		end

		local card_h = NOTIF_HEADER_H + (if collapsed then 0 else (items_h + 6))
		total_h += card_h + (if #group_rows > 0 then NOTIF_GROUP_GAP else 0)

		table.insert(group_rows, {
			key = gkey,
			app_name = run.app_name,
			app_icon = run.app_icon,
			has_icon = run.app_icon ~= "",
			n_items = #run.items,
			collapsed = collapsed,
			card_h = card_h,
			items = item_rows,
		})
		table.insert(group_views, {
			key = gkey,
			items = run.items,
		})
	end

	notif_current_groups = group_views
	model.notif_groups = group_rows
	fact.notif_view_n = #group_rows
	fact.notif_content_h = total_h
	publish_toasts()
end

local function notif_archive_record(r: NotifRecord, close_dbus: boolean)
	-- Remove from active list and toasts
	local _, idx = notif_find_by_uid(notif_active, r.uid)
	if idx then
		table.remove(notif_active, idx)
	end
	toast_remove_uid(r.uid)
	if r.dbus_id ~= nil then
		local id = r.dbus_id
		notif_known_dbus[id] = nil
		if close_dbus then
			notif_suppressed_dbus[id] = true
			pcall(sys.call, "notifications.dismiss", id)
		end
		r.dbus_id = nil
	end
	r.actions = {}
	r.has_default = false
	r.seen = true
	-- Insert into history in chronological order (newest first) without duplicating uid
	if not notif_find_by_uid(notif_history, r.uid) then
		local insert_at = 1
		for i, h in notif_history do
			if r.time >= h.time then
				insert_at = i
				break
			end
			insert_at = i + 1
		end
		table.insert(notif_history, insert_at, r)
	end
end

local function notif_delete_from_history(r: NotifRecord)
	local _, idx = notif_find_by_uid(notif_history, r.uid)
	if idx then
		table.remove(notif_history, idx)
	end
	notif_expanded[r.uid] = nil
end

-- Load persisted notifications from disk (`notifications.json`)
do
	local saved_n = sys.ask("files.read", NOTIF_FILE, "json")
	if type(saved_n) == "table" then
		if type(saved_n.config) == "table" then
			if type(saved_n.config.max_history) == "number" and saved_n.config.max_history >= 10 then
				notif_cfg_max_history = math.floor(saved_n.config.max_history)
			end
			if type(saved_n.config.max_age_days) == "number" and saved_n.config.max_age_days >= 1 then
				notif_cfg_max_age_days = math.floor(saved_n.config.max_age_days)
			end
			if type(saved_n.config.toast_ms) == "number" and saved_n.config.toast_ms >= 1000 then
				notif_cfg_toast_ms = math.floor(saved_n.config.toast_ms)
			end
		end
		local function load_list(raw: any, dest: { NotifRecord })
			if type(raw) ~= "table" then
				return
			end
			for _, item in raw do
				if type(item) == "table" then
					local ts = tonumber(item.time) or 0
					local app = notif_trim_str(item.app)
					if app == "" then
						app = "Notification"
					end
					local akey = notif_trim_str(item.app_key)
					if akey == "" then
						akey = string.lower(app)
					end
					local uid = notif_trim_str(item.uid)
					if uid == "" then
						uid = notif_next_uid("r", ts)
					end
					local thumb = notif_trim_str(item.thumb)
					table.insert(dest, {
						uid = uid,
						dbus_id = nil,
						app = app,
						app_key = akey,
						app_icon = notif_trim_str(item.app_icon),
						thumb = thumb,
						has_thumb = thumb ~= "",
						title = notif_trim_str(item.title),
						body = notif_clean_body(item.body),
						urgency = notif_parse_urgency(item.urgency),
						time = ts,
						actions = {},
						has_default = false,
						seen = item.seen == true,
					})
				end
			end
		end
		load_list(saved_n.active, notif_active)
		load_list(saved_n.history, notif_history)
		notif_prune_records()
	end
end

-- Watch Pleamar's org.freedesktop.Notifications service and enable keep(true)
-- once the watcher is attached (and re-assert on reports in case another daemon
-- handed off ownership after startup).
local notif_keep_set = false
local function ensure_notif_keep()
	if not notif_keep_set then
		local ok = pcall(sys.call, "notifications.keep", true)
		if ok then
			notif_keep_set = true
		end
	end
end

sys.watch("notifications", function(list)
	ensure_notif_keep()
	if type(list) ~= "table" then
		return
	end
	local present_ids: { [number]: boolean } = {}
	local changed = false
	local new_toast = false

	-- Walk oldest-to-newest so inserting at index 1 keeps newest at top
	for idx = #list, 1, -1 do
		local n = list[idx]
		if type(n) ~= "table" then
			continue
		end
		local id = tonumber(n.id)
		if not id then
			continue
		end
		present_ids[id] = true
		if notif_suppressed_dbus[id] then
			continue
		end

		local app_name, app_key = notif_resolve_app(n.app or "", n.desktop or "")
		local app_icon = notif_resolve_icon(n.icon or "", n.desktop or "", n.app or "")
		local img = notif_decode_path(n.image or "")
		local thumb = if img ~= "" then img else app_icon
		local title = notif_trim_str(n.title)
		local body = notif_clean_body(n.body)
		local urgency = notif_parse_urgency(n.urgency)
		local ts = tonumber(n.time) or os.time()

		local acts: { NotifAction } = {}
		local has_default = false
		if type(n.actions) == "table" then
			for _, a in n.actions do
				if type(a) == "table" then
					local k = notif_trim_str(a.key)
					local lbl = notif_trim_str(a.label)
					if k == "default" then
						has_default = true
					elseif k ~= "" and lbl ~= "" and #acts < 3 then
						table.insert(acts, { key = k, label = lbl })
					end
				end
			end
		end

		local existing = notif_known_dbus[id]
		if existing then
			local updated = (existing.title ~= title or existing.body ~= body or existing.thumb ~= thumb or existing.urgency ~= urgency)
			existing.app = app_name
			existing.app_key = app_key
			existing.app_icon = app_icon
			existing.thumb = thumb
			existing.has_thumb = thumb ~= ""
			existing.title = title
			existing.body = body
			existing.urgency = urgency
			existing.time = ts
			existing.actions = acts
			existing.has_default = has_default
			if updated then
				changed = true
			end
		else
			local rec: NotifRecord = {
				uid = notif_next_uid("d" .. tostring(id), ts),
				dbus_id = id,
				app = app_name,
				app_key = app_key,
				app_icon = app_icon,
				thumb = thumb,
				has_thumb = thumb ~= "",
				title = title,
				body = body,
				urgency = urgency,
				time = ts,
				actions = acts,
				has_default = has_default,
				seen = fact.notif_open == true and fact.notif_tab == "active",
			}
			notif_known_dbus[id] = rec
			table.insert(notif_active, 1, rec)
			changed = true

			-- Queue a live bottom-right toast unless Center is open or DND suppresses it
			if not fact.notif_open and (not fact.notif_dnd or urgency == 2) then
				table.insert(toast_queue, 1, rec.uid)
				toast_remaining_ms[rec.uid] = if urgency == 2 then math.huge else notif_cfg_toast_ms
				while #toast_queue > NOTIF_MAX_TOASTS do
					local dropped = table.remove(toast_queue)
					if dropped then
						toast_remaining_ms[dropped] = nil
					end
				end
				new_toast = true
			end
		end
	end

	-- Notifications that disappeared from D-Bus without the user dismissing them
	-- stay in `notif_active` so nothing silently vanishes from the Center; only
	-- detach their dead D-Bus handle & actions.
	for id, rec in notif_known_dbus do
		if not present_ids[id] then
			notif_known_dbus[id] = nil
			rec.dbus_id = nil
			if #rec.actions > 0 or rec.has_default then
				rec.actions = {}
				rec.has_default = false
				changed = true
			end
		end
	end
	for id, _ in notif_suppressed_dbus do
		if not present_ids[id] then
			notif_suppressed_dbus[id] = nil
		end
	end

	if new_toast and not fact.notif_open then
		notif_set_target_output(nil)
	end
	if changed or new_toast then
		notif_save()
		publish_notifications()
	end
end)
ensure_notif_keep()

-- 250ms toast countdown ticker (pauses while hovered; critical stays pinned)
every(250, function()
	if #toast_queue == 0 or toast_hovered then
		return
	end
	local expired = false
	for i = #toast_queue, 1, -1 do
		local uid = toast_queue[i]
		local rem = toast_remaining_ms[uid]
		if rem ~= nil and rem ~= math.huge then
			rem -= 250
			if rem <= 0 then
				table.remove(toast_queue, i)
				toast_remaining_ms[uid] = nil
				expired = true
			else
				toast_remaining_ms[uid] = rem
			end
		end
	end
	if expired then
		publish_toasts()
	end
end)

-- Refresh relative/24h timestamps when clock format changes or every minute
on("fact:clock_24h", function()
	publish_notifications()
end)
every(60000, function()
	if fact.notif_open or #toast_queue > 0 then
		publish_notifications()
	end
end)

local function notif_mark_active_seen()
	local dirty = false
	for _, r in notif_active do
		if not r.seen then
			r.seen = true
			dirty = true
		end
	end
	if dirty then
		notif_save()
	end
end

local function notif_open_on(scr: number?)
	notif_set_target_output(scr)
	-- Mutually exclusive with Control Center & Toolbar
	if fact.cc_open then
		fact.cc_open = false
		cc_closed()
	end
	if fact.toolbar_open then
		fact.toolbar_open = false
		picker_close()
	end
	-- Opening the Center clears live popups (they are right inside Active)
	toast_queue = {}
	toast_remaining_ms = {}
	toast_hovered = false
	fact.notif_tab = "active"
	notif_mark_active_seen()
	fact.notif_open = true
	moving()
	publish_notifications()
end

local function notif_close_now()
	if not fact.notif_open then
		return
	end
	fact.notif_open = false
	moving()
	after(GROW_MS, function()
		if not fact.notif_open then
			fact.notif_tab = "active"
			publish_notifications()
		end
	end)
end

on("fact:notif_open", function(open)
	if open then
		if fact.cc_open then
			fact.cc_open = false
			cc_closed()
		end
		if fact.toolbar_open then
			fact.toolbar_open = false
			picker_close()
		end
		toast_queue = {}
		toast_remaining_ms = {}
		toast_hovered = false
		notif_mark_active_seen()
		publish_notifications()
	end
	moving()
end)

on("notif_toggle", function(p)
	local scr = tonumber(arg(p, "s", 1))
	if fact.notif_open then
		if scr ~= nil and scr >= 0 and scr ~= fact.notif_screen then
			notif_open_on(scr)
		else
			notif_close_now()
		end
	else
		notif_open_on(scr)
	end
end)

on("notif_close", function()
	notif_close_now()
end)

on("notif_dnd_toggle", function()
	fact.notif_dnd = not fact.notif_dnd
	save_settings()
end)

on("notif_tab_toggle", function()
	fact.notif_tab = if fact.notif_tab == "active" then "history" else "active"
	if fact.notif_tab == "active" then
		notif_mark_active_seen()
	end
	moving()
	publish_notifications()
end)

on("notif_clear_all", function()
	if fact.notif_tab == "history" then
		notif_history = {}
		notif_expanded = {}
	else
		local snapshot = {}
		for _, r in notif_active do
			table.insert(snapshot, r)
		end
		for _, r in snapshot do
			notif_archive_record(r, true)
		end
	end
	moving()
	notif_save()
	publish_notifications()
end)

on("notif_group_toggle", function(p)
	local gi = tonumber(arg(p, "g", 1))
	if gi == nil then
		return
	end
	local gv = notif_current_groups[gi + 1]
	if not gv then
		return
	end
	notif_collapsed[gv.key] = not (notif_collapsed[gv.key] == true)
	moving()
	publish_notifications()
end)

on("notif_group_clear", function(p)
	local gi = tonumber(arg(p, "g", 1))
	if gi == nil then
		return
	end
	local gv = notif_current_groups[gi + 1]
	if not gv then
		return
	end
	if fact.notif_tab == "history" then
		for _, r in gv.items do
			notif_delete_from_history(r)
		end
	else
		for _, r in gv.items do
			notif_archive_record(r, true)
		end
	end
	notif_collapsed[gv.key] = nil
	moving()
	notif_save()
	publish_notifications()
end)

on("notif_item_toggle", function(p)
	local gi = tonumber(arg(p, "g", 1))
	local ii = tonumber(arg(p, "i", 2))
	if gi == nil or ii == nil then
		return
	end
	local gv = notif_current_groups[gi + 1]
	if not gv or not gv.items[ii + 1] then
		return
	end
	local r = gv.items[ii + 1]
	local cur = if notif_expanded[r.uid] ~= nil then notif_expanded[r.uid] else (#r.actions > 0)
	notif_expanded[r.uid] = not cur
	moving()
	publish_notifications()
end)

on("notif_item_dismiss", function(p)
	local gi = tonumber(arg(p, "g", 1))
	local ii = tonumber(arg(p, "i", 2))
	if gi == nil or ii == nil then
		return
	end
	local gv = notif_current_groups[gi + 1]
	if not gv or not gv.items[ii + 1] then
		return
	end
	local r = gv.items[ii + 1]
	if fact.notif_tab == "history" then
		notif_delete_from_history(r)
	else
		notif_archive_record(r, true)
	end
	moving()
	notif_save()
	publish_notifications()
end)

on("notif_item_click", function(p)
	local gi = tonumber(arg(p, "g", 1))
	local ii = tonumber(arg(p, "i", 2))
	if gi == nil or ii == nil then
		return
	end
	local gv = notif_current_groups[gi + 1]
	if not gv or not gv.items[ii + 1] then
		return
	end
	local r = gv.items[ii + 1]
	if fact.notif_tab == "active" and r.dbus_id ~= nil and r.has_default then
		local id = r.dbus_id
		pcall(sys.call, "notifications.invoke", id, "default")
		notif_archive_record(r, true)
		notif_save()
		publish_notifications()
		notif_close_now()
		return
	end
	local cur = if notif_expanded[r.uid] ~= nil then notif_expanded[r.uid] else (#r.actions > 0)
	notif_expanded[r.uid] = not cur
	moving()
	publish_notifications()
end)

on("notif_item_action", function(p)
	local gi = tonumber(arg(p, "g", 1))
	local ii = tonumber(arg(p, "i", 2))
	local ai = tonumber(arg(p, "a", 3))
	if gi == nil or ii == nil or ai == nil then
		return
	end
	local gv = notif_current_groups[gi + 1]
	if not gv or not gv.items[ii + 1] then
		return
	end
	local r = gv.items[ii + 1]
	local act = r.actions[ai + 1]
	if r.dbus_id ~= nil and act then
		local id = r.dbus_id
		pcall(sys.call, "notifications.invoke", id, act.key)
		notif_archive_record(r, true)
		notif_save()
		publish_notifications()
	end
end)

on("notif_toast_hover", function(p)
	local v = tonumber(arg(p, "v", 1)) or 0
	toast_hovered = (v > 0.5)
end)

on("notif_toast_dismiss", function(p)
	local ti = tonumber(arg(p, "t", 1))
	if ti == nil then
		return
	end
	local uid = toast_queue[ti + 1]
	if not uid then
		return
	end
	local r = notif_find_by_uid(notif_active, uid)
	if r then
		notif_archive_record(r, true)
		notif_save()
	else
		toast_remove_uid(uid)
	end
	publish_notifications()
end)

on("notif_toast_click", function(p)
	local ti = tonumber(arg(p, "t", 1))
	if ti == nil then
		return
	end
	local uid = toast_queue[ti + 1]
	if not uid then
		return
	end
	local r = notif_find_by_uid(notif_active, uid)
	if r and r.dbus_id ~= nil and r.has_default then
		local id = r.dbus_id
		pcall(sys.call, "notifications.invoke", id, "default")
		notif_archive_record(r, true)
		notif_save()
		publish_notifications()
		return
	end
	notif_open_on(fact.notif_screen)
end)

on("notif_toast_action", function(p)
	local ti = tonumber(arg(p, "t", 1))
	local ai = tonumber(arg(p, "a", 2))
	if ti == nil or ai == nil then
		return
	end
	local uid = toast_queue[ti + 1]
	if not uid then
		return
	end
	local r = notif_find_by_uid(notif_active, uid)
	if not r then
		return
	end
	local act = r.actions[ai + 1]
	if r.dbus_id ~= nil and act then
		local id = r.dbus_id
		pcall(sys.call, "notifications.invoke", id, act.key)
		notif_archive_record(r, true)
		notif_save()
		publish_notifications()
	end
end)

publish_notifications()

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
		if text.notif_output == "" or screen_names()[text.notif_output] == nil then
			notif_set_target_output(nil)
		end
	end
end

on("shown", check_screens)
every(2000, check_screens)
---------------------------------------------------------------------------
-- Keyboard shortcuts
---------------------------------------------------------------------------

-- Saturn's bindings (Saturn Settings, Keybindings) run `saturn-shortcut N`,
-- which is `pleamar --say saturn "emit shortcut N"`; each opens on the
-- focused Output. The numbers are kept by Settings (settings_keybindings.luau,
-- SATURN_SHORTCUTS): change neither without the other.
on("shortcut", function(p)
	local n = tonumber(arg(p, "n")) or 0
	local scr = resolve_focused_output()
	if n >= 1 and n <= 3 then
		-- The Launcher: on All, Emoji or Clipboard.
		launcher.toggle(scr, ({ 0, 5, 4 })[n])
	elseif n == 4 then
		-- The Control Center, as its button does.
		local here = fact.cc_open and fact.cc_screen == scr and fact.cc_page == "main"
		if fact.cc_open and fact.cc_page == "launcher" then
			ln_closed()
		end
		moving()
		fact.toolbar_open = false
		if here then
			fact.cc_open = false
			cc_closed()
		else
			picker_close()
			fact.cc_page = "main"
			fact.cc_screen = scr
			fact.cc_open = true
		end
	elseif n == 5 then
		-- The Toolbar, as its button does.
		moving()
		if fact.cc_open then
			fact.cc_open = false
			cc_closed()
		end
		fact.toolbar_open = not (fact.toolbar_open and fact.toolbar_screen == scr)
		fact.toolbar_screen = scr
	elseif n == 6 then
		if fact.notif_open and fact.notif_screen == scr then
			notif_close_now()
		else
			notif_open_on(scr)
		end
	elseif n == 7 then
		open_snap(scr)
	elseif n == 8 then
		picker_toggle()
	elseif n == 9 then
		open_pinboard()
	elseif n == 10 then
		open_settings()
	elseif n == 11 then
		fact.pinned = not fact.pinned
		save_settings()
	end
end)

subscribe()
