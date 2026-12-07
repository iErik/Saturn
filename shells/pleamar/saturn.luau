--!strict
-- The Pleamar Shell's logic: everything that is not drawing (docs/architecture.md §3).
--
--   * the saturnctl bridge: `saturnctl subscribe compositor` gives the
--     Workspaces, one JSON event per line; `saturnctl activate-workspace <id>`
--     switches (docs/saturnctl-protocol.md, "CLI as a transport");
--   * brightness: ddcutil (DDC/CI) for external monitors, Pleamar's
--     `brightness` service for a laptop's own panel;
--   * audio, Wi-Fi and Bluetooth commands, through Pleamar's services;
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
local workspaces = {} -- the last list saturnctl sent, protocol objects

local function publish_workspaces()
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

	-- Per monitor copy: how many Workspaces it shows, and the place (from 0)
	-- of the active one, which its indicator glides to.
	local strips = {}
	for i = 1, MAX_SCREENS do
		strips[i] = { n = 0, active = -1 }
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
		publish_workspaces()
	elseif msg.event == "workspaces.changed" then
		workspaces = msg.data or {}
		publish_workspaces()
	end
end

-- Runs `saturnctl subscribe` and starts it again, with backoff, whenever it
-- ends: the Daemon is not running yet, or went away.
local subscribe: () -> ()

local function retry_later(why: string)
	fact.daemon_up = false
	workspaces = {}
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
	model.mon = rows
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
	set_light(fact.card_screen, arg(v, "v"))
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
-- Audio, Wi-Fi, Bluetooth
---------------------------------------------------------------------------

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

local wifi_on = false
sys.watch("network", function(n)
	wifi_on = n.wifi == true
end)
on("toggle_wifi", function()
	sys.call("network.wifi", not wifi_on)
end)

local bt_powered = false
sys.watch("bluetooth", function(b)
	bt_powered = b.powered == true
end)
on("toggle_bt", function()
	sys.call("bluetooth.power", not bt_powered)
end)

---------------------------------------------------------------------------
-- The open card
---------------------------------------------------------------------------

-- Opening the brightness card reads the monitor again: someone may have
-- changed it from its own buttons.
on("fact:card", function(card)
	if card == 2 then
		local name = screen_name(fact.card_screen)
		if name and ddc_bus[name] then
			read_ddc(name)
		end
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

local function save_settings()
	sys.call("files.write", SETTINGS, { skin = fact.skin, pinned = fact.pinned })
end

on("fact:skin", save_settings)
on("fact:pinned", save_settings)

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
