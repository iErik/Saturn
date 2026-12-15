--!strict
-- Saturn Settings logic: drives the Tile Grid home, live search, Appearance
-- customization (live Pleamar Shell + gsettings + matugen + saturnctl), and
-- About system & hardware diagnostics.

local BACKEND = "scripts/settings_backend.py"
local STARTUP_CACHE = "startup_cache.json"
local APPLY_DEBOUNCE_MS = 140
local HUD_MS = 2200

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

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

local function clamp(v: number, lo: number, hi: number): number
	if v < lo then
		return lo
	elseif v > hi then
		return hi
	end
	return v
end

local function round(v: number): number
	return math.floor(v + 0.5)
end

local function trim(s: string): string
	return (string.match(s, "^%s*(.-)%s*$") or "")
end

local function hex_to_rgb(hex: string): (number, number, number)
	local s = string.gsub(hex or "", "^#", "")
	if #s ~= 6 then
		return 0.612, 0.769, 1.0
	end
	local r = tonumber(string.sub(s, 1, 2), 16) or 156
	local g = tonumber(string.sub(s, 3, 4), 16) or 196
	local b = tonumber(string.sub(s, 5, 6), 16) or 255
	return r / 255, g / 255, b / 255
end

local function format_int(n: number): string
	local s = tostring(math.floor(n))
	local out = s
	while true do
		local next_s, k = string.gsub(out, "^(-?%d+)(%d%d%d)", "%1,%2")
		out = next_s
		if k == 0 then
			break
		end
	end
	return out
end

local function basename(path: string): string
	return (string.match(path, "([^/]+)$") or path)
end

---------------------------------------------------------------------------
-- HUD toast
---------------------------------------------------------------------------

local hud_token = 0
local function show_hud(msg: string)
	hud_token += 1
	local token = hud_token
	text.hud_text = msg
	fact.hud_open = true
	after(HUD_MS, function()
		if token == hud_token then
			fact.hud_open = false
		end
	end)
end

---------------------------------------------------------------------------
-- Presets & Section Catalogue
---------------------------------------------------------------------------

type Swatch = {
	name: string,
	hex: string,
	light: boolean?,
}

local ACCENT_PRESETS: { Swatch } = {
	{ name = "Ice Blue", hex = "#9cc4ff" },
	{ name = "Cyan", hex = "#6ee7e7" },
	{ name = "Mint", hex = "#7ce8b5" },
	{ name = "Lavender", hex = "#b8a4ff" },
	{ name = "Rose", hex = "#ff99b8" },
	{ name = "Amber", hex = "#ffc478" },
	{ name = "Coral", hex = "#ff8e72" },
	{ name = "Silver", hex = "#d4dbe6" },
}

local TINT_PRESETS: { Swatch } = {
	{ name = "Frost White", hex = "#eef2f8", light = true },
	{ name = "Sky", hex = "#60a5fa", light = true },
	{ name = "Teal", hex = "#2dd4bf", light = true },
	{ name = "Violet", hex = "#a78bfa", light = true },
	{ name = "Rose", hex = "#f472b6", light = true },
	{ name = "Amber", hex = "#fbbf24", light = true },
	{ name = "Obsidian", hex = "#14171c", light = false },
}

type SectionDef = {
	id: number,
	page: string,
	title: string,
	default_sub: string,
	cr: number,
	cg: number,
	cb: number,
	upcoming: boolean,
	phase_label: string,
	soon_desc: string,
	keywords: { { term: string, label: string } },
}

local SECTIONS: { SectionDef } = {
	{
		id = 0,
		page = "appearance",
		title = "Appearance",
		default_sub = "Liquid Glass · Dark",
		cr = 0.61, cg = 0.77, cb = 1.0,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "widget style", label = "Widget Style" },
			{ term = "liquid glass", label = "Liquid Glass" },
			{ term = "solid", label = "Widget Style" },
			{ term = "accent", label = "Accent Color" },
			{ term = "tint", label = "Liquid Glass Tint" },
			{ term = "dynamic", label = "Dynamic Color" },
			{ term = "matugen", label = "Dynamic Color" },
			{ term = "font", label = "Font Family & Size" },
			{ term = "dark", label = "Color Scheme" },
			{ term = "light", label = "Color Scheme" },
			{ term = "theme", label = "Color Scheme & Themes" },
			{ term = "cursor", label = "Cursor Theme & Size" },
			{ term = "pointer", label = "Cursor Size" },
			{ term = "icon", label = "Icon Theme" },
			{ term = "corner", label = "Corner Size" },
			{ term = "rounded", label = "Corner Size" },
			{ term = "gap", label = "Window Gaps" },
			{ term = "border", label = "Border Size" },
			{ term = "blur", label = "Blur Intensity" },
			{ term = "noise", label = "Blur Noise Intensity" },
			{ term = "passes", label = "Blur Passes" },
			{ term = "offset", label = "Blur Offset" },
			{ term = "saturation", label = "Blur Saturation" },
			{ term = "frost", label = "Glass Frost" },
			{ term = "refraction", label = "Liquid Glass Refraction" },
			{ term = "dispersion", label = "Liquid Glass Refraction" },
			{ term = "optics", label = "Liquid Glass Refraction" },
		},
	},
	{
		id = 16,
		page = "control_bar",
		title = "Control Bar",
		default_sub = "Pinned · Fit",
		cr = 0.38, cg = 0.86, cb = 0.90,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "control bar", label = "Control Bar" },
			{ term = "bar", label = "Control Bar Width" },
			{ term = "dock", label = "Control Bar & Dock" },
			{ term = "pill", label = "Control Bar Pill" },
			{ term = "autohide", label = "Intelligent Auto-hide" },
			{ term = "auto-hide", label = "Intelligent Auto-hide" },
			{ term = "auto hide", label = "Intelligent Auto-hide" },
			{ term = "intelligent", label = "Intelligent Auto-hide" },
			{ term = "smart", label = "Intelligent Auto-hide" },
			{ term = "dodge", label = "Intelligent Auto-hide" },
			{ term = "overlap", label = "Intelligent Auto-hide" },
			{ term = "pin", label = "Pin Control Bar" },
			{ term = "width", label = "Bar Width" },
			{ term = "full width", label = "Full Width Bar" },
			{ term = "compact", label = "Fit Contents Width" },
			{ term = "fit", label = "Fit Contents Width" },
			{ term = "percent", label = "Bar Width (%)" },
			{ term = "pixel", label = "Fixed Bar Width (px)" },
			{ term = "top", label = "Screen Edge (Top / Bottom)" },
			{ term = "bottom", label = "Screen Edge (Top / Bottom)" },
			{ term = "position", label = "Screen Edge & Alignment" },
			{ term = "align", label = "Horizontal Alignment" },
			{ term = "left", label = "Left Alignment" },
			{ term = "center", label = "Center Alignment" },
			{ term = "right", label = "Right Alignment" },
			{ term = "spacing", label = "Control Bar Spacing" },
			{ term = "margin", label = "Screen Edge Spacing" },
			{ term = "edge", label = "Screen Edge Spacing" },
			{ term = "padding", label = "Control Bar Spacing" },
			{ term = "window", label = "Window Spacing" },
			{ term = "clearance", label = "Window Spacing" },
			{ term = "corner", label = "Widget Corner Radius" },
			{ term = "radius", label = "Widget Corner Radius" },
			{ term = "rounded", label = "Widget Corner Radius" },
		},
	},
	{
		id = 1,
		page = "wallpaper",
		title = "Wallpaper",
		default_sub = "Folder & per-Output picker",
		cr = 0.48, cg = 0.88, cb = 0.74,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "wallpaper", label = "Wallpaper Gallery" },
			{ term = "background", label = "Wallpaper Gallery" },
			{ term = "screen", label = "Per-Output Wallpaper" },
			{ term = "awww", label = "Wallpaper Daemon" },
		},
	},
	{
		id = 2,
		page = "display",
		title = "Display",
		default_sub = "Layout, resolution & Hz",
		cr = 0.45, cg = 0.82, cb = 0.98,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "display", label = "Display Arrangement" },
			{ term = "monitor", label = "Display Arrangement" },
			{ term = "output", label = "Outputs" },
			{ term = "resolution", label = "Resolution" },
			{ term = "refresh", label = "Refresh Rate" },
			{ term = "hz", label = "Refresh Rate" },
			{ term = "orientation", label = "Orientation" },
			{ term = "rotate", label = "Orientation" },
			{ term = "primary", label = "Primary Display" },
		},
	},
	{
		id = 3,
		page = "apps",
		title = "Default Apps",
		default_sub = "Browser, terminal & files",
		cr = 0.74, cg = 0.65, cb = 1.0,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "default", label = "Default Applications" },
			{ term = "application", label = "Default Applications" },
			{ term = "browser", label = "Web Browser" },
			{ term = "terminal", label = "Terminal" },
			{ term = "file", label = "File Manager" },
			{ term = "editor", label = "Text Editor" },
			{ term = "image", label = "Image Viewer" },
			{ term = "video", label = "Video Player" },
		},
	},
	{
		id = 14,
		page = "keybindings",
		title = "Keybindings",
		default_sub = "Window & Shell shortcuts",
		cr = 0.98, cg = 0.78, cb = 0.44,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "keybind", label = "Keybindings" },
			{ term = "keybindings", label = "Keybindings" },
			{ term = "key binding", label = "Keybindings" },
			{ term = "shortcut", label = "Shortcuts" },
			{ term = "hotkey", label = "Hotkeys" },
			{ term = "binding", label = "Keybindings" },
			{ term = "launcher", label = "Launcher Shortcut" },
		},
	},
	{
		id = 4,
		page = "location",
		title = "Location",
		default_sub = "Timezone, clock & weather",
		cr = 1.0, cg = 0.76, cb = 0.46,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "location", label = "Location & Region" },
			{ term = "region", label = "Region & Locale" },
			{ term = "locale", label = "Locale" },
			{ term = "timezone", label = "Timezone" },
			{ term = "clock", label = "Clock Format" },
			{ term = "time", label = "Date & Time" },
			{ term = "24", label = "24-hour Clock" },
			{ term = "12", label = "12-hour Clock" },
			{ term = "weather", label = "Weather Location" },
		},
	},
	{
		id = 5,
		page = "power",
		title = "Power",
		default_sub = "Profile, sleep & hibernate",
		cr = 1.0, cg = 0.58, cb = 0.68,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "power", label = "Power Management" },
			{ term = "profile", label = "Power Profile" },
			{ term = "battery", label = "Energy Saving" },
			{ term = "sleep", label = "Sleep & Suspend" },
			{ term = "suspend", label = "Sleep & Suspend" },
			{ term = "hibernate", label = "Hibernation" },
			{ term = "idle", label = "Idle Timeouts" },
			{ term = "lid", label = "Lid Action" },
		},
	},
	{
		id = 7,
		page = "services",
		title = "Services",
		default_sub = "Systemd units, code & logs",
		cr = 0.42, cg = 0.88, cb = 0.68,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "service", label = "Systemd Services" },
			{ term = "services", label = "Systemd Services" },
			{ term = "systemd", label = "Systemd Units" },
			{ term = "daemon", label = "Systemd Daemons" },
			{ term = "daemons", label = "Systemd Daemons" },
			{ term = "background", label = "Background Processes" },
			{ term = "process", label = "Background Processes" },
			{ term = "unit", label = "Systemd Units" },
			{ term = "timer", label = "Systemd Timers" },
			{ term = "socket", label = "Systemd Sockets" },
			{ term = "mount", label = "Systemd Mounts" },
			{ term = "path", label = "Systemd Paths" },
			{ term = "boot", label = "Autostart & Boot Units" },
			{ term = "autostart", label = "Autostart & Boot Units" },
			{ term = "enable", label = "Enable / Disable Units" },
			{ term = "logs", label = "Journal Logs" },
			{ term = "journal", label = "Journal Logs" },
		},
	},
	{
		id = 8,
		page = "mouse",
		title = "Mouse",
		default_sub = "Pointer speed & scroll",
		cr = 0.56, cg = 0.84, cb = 1.0,
		upcoming = true,
		phase_label = "Soon",
		soon_desc = "",
		keywords = {
			{ term = "mouse", label = "Mouse & Pointer" },
			{ term = "touchpad", label = "Touchpad" },
			{ term = "pointer", label = "Pointer Speed" },
			{ term = "scroll", label = "Natural Scroll" },
			{ term = "sensitivity", label = "Sensitivity" },
			{ term = "accel", label = "Acceleration" },
		},
	},
	{
		id = 9,
		page = "keyboard",
		title = "Keyboard",
		default_sub = "Layouts, repeat & shortcuts",
		cr = 0.78, cg = 0.70, cb = 1.0,
		upcoming = true,
		phase_label = "Soon",
		soon_desc = "",
		keywords = {
			{ term = "keyboard", label = "Keyboard" },
			{ term = "layout", label = "Keyboard Layout" },
			{ term = "keymap", label = "Keymap" },
			{ term = "repeat", label = "Key Repeat" },
			{ term = "input", label = "Input Devices" },
		},
	},
	{
		id = 10,
		page = "network",
		title = "Network",
		default_sub = "Wi-Fi, Ethernet & VPN",
		cr = 0.38, cg = 0.82, cb = 0.96,
		upcoming = true,
		phase_label = "Soon",
		soon_desc = "",
		keywords = {
			{ term = "network", label = "Network" },
			{ term = "wifi", label = "Wi-Fi" },
			{ term = "wi-fi", label = "Wi-Fi" },
			{ term = "ethernet", label = "Ethernet" },
			{ term = "vpn", label = "VPN" },
			{ term = "internet", label = "Internet" },
			{ term = "proxy", label = "Proxy" },
			{ term = "dns", label = "DNS" },
		},
	},
	{
		id = 13,
		page = "bluetooth",
		title = "Bluetooth",
		default_sub = "Paired devices & audio",
		cr = 0.48, cg = 0.68, cb = 1.0,
		upcoming = true,
		phase_label = "Soon",
		soon_desc = "",
		keywords = {
			{ term = "bluetooth", label = "Bluetooth" },
			{ term = "wireless", label = "Wireless Devices" },
			{ term = "pair", label = "Pairing" },
			{ term = "headphones", label = "Audio Devices" },
		},
	},
	{
		id = 15,
		page = "sound",
		title = "Sound",
		default_sub = "Output, input & volume",
		cr = 0.98, cg = 0.62, cb = 0.86,
		upcoming = true,
		phase_label = "Soon",
		soon_desc = "",
		keywords = {
			{ term = "sound", label = "Sound" },
			{ term = "audio", label = "Audio" },
			{ term = "volume", label = "Volume" },
			{ term = "speaker", label = "Output Device" },
			{ term = "output", label = "Output Device" },
			{ term = "microphone", label = "Input Device" },
			{ term = "mic", label = "Input Device" },
			{ term = "input", label = "Input Device" },
			{ term = "mute", label = "Mute" },
		},
	},
	{
		id = 11,
		page = "notifications",
		title = "Notifications",
		default_sub = "Alerts & Do Not Disturb",
		cr = 1.0, cg = 0.68, cb = 0.48,
		upcoming = true,
		phase_label = "Soon",
		soon_desc = "",
		keywords = {
			{ term = "notification", label = "Notifications" },
			{ term = "alert", label = "Alerts" },
			{ term = "dnd", label = "Do Not Disturb" },
			{ term = "disturb", label = "Do Not Disturb" },
			{ term = "banner", label = "Banners" },
		},
	},
	{
		id = 12,
		page = "users",
		title = "Users and Groups",
		default_sub = "Accounts, roles & login",
		cr = 0.96, cg = 0.56, cb = 0.74,
		upcoming = true,
		phase_label = "Soon",
		soon_desc = "",
		keywords = {
			{ term = "user", label = "Users" },
			{ term = "group", label = "Groups" },
			{ term = "account", label = "Accounts" },
			{ term = "password", label = "Password" },
			{ term = "login", label = "Login" },
			{ term = "admin", label = "Administrator" },
		},
	},
	{
		id = 6,
		page = "about",
		title = "About",
		default_sub = "System & hardware info",
		cr = 0.78, cg = 0.84, cb = 0.92,
		upcoming = false,
		phase_label = "",
		soon_desc = "",
		keywords = {
			{ term = "about", label = "About System" },
			{ term = "system", label = "System Information" },
			{ term = "distro", label = "Distribution" },
			{ term = "compositor", label = "Compositor" },
			{ term = "shell", label = "Shell Info" },
			{ term = "update", label = "System Updates" },
			{ term = "uptime", label = "Uptime" },
			{ term = "package", label = "Packages Installed" },
			{ term = "aur", label = "AUR Packages" },
			{ term = "nix", label = "Nix Derivations" },
			{ term = "hardware", label = "Hardware Info" },
			{ term = "cpu", label = "CPU" },
			{ term = "gpu", label = "GPU" },
			{ term = "ram", label = "Memory (RAM)" },
			{ term = "memory", label = "Memory (RAM)" },
			{ term = "storage", label = "Total Storage" },
			{ term = "disk", label = "Total Storage" },
		},
	},
}

---------------------------------------------------------------------------
-- Live State
---------------------------------------------------------------------------

local state = {
	widget_style = "liquid",
	color_scheme = "dark",
	accent_color = "#9cc4ff",
	tint_color = "#14171c",
	tint_intensity = 24,
	use_custom_accent = false,
	use_custom_tint = false,
	dynamic_color = false,
	font_family = "Geist",
	font_size = 11,
	cursor_theme = "",
	cursor_size = 24,
	icon_theme = "",
	corner_size = 22,
	widget_corner_size = 22,
	gaps = 10,
	border_size = 2,
	blur_enabled = true,
	blur_intensity = 50,
	blur_noise = 8,
	blur_frost = 30,
	refraction_intensity = 50,
	blur_advanced = false,
	blur_passes = 3,
	blur_offset = 3.0,
	blur_saturation = 120,
}

local about_summary = "System & hardware info"
local svc_tile_summary = "Systemd units, code & logs"
local wp_summary = "Folder & per-Output picker"
local disp_summary = "Layout, resolution & Hz"
local apps_summary = "Browser, terminal & files"
local loc_summary = "Timezone, clock & weather"
local pwr_summary = "Profile, sleep & hibernate"
local win_w = 880
local installed_fonts: { string } = { "Geist" }
local installed_cursors: { string } = {}
local installed_icons: { string } = {}

-- 0=font, 1=cursor, 2=icon, 3=resolution, 4..9=default apps, 10=timezone
local picker_kind = -1
local picker_filtered: { string } = {}
local picker_filtered_vals: { string } = {}
local visible_tile_ids: { number } = {}

-- Default Apps state
type AppEntry = { id: string, name: string }
local APP_CAT_FOR_PICKER: { [number]: string } = {
	[4] = "browser",
	[5] = "files",
	[6] = "terminal",
	[7] = "editor",
	[8] = "image",
	[9] = "video",
}
local apps_current: { [string]: AppEntry } = {}
local apps_candidates: { [string]: { AppEntry } } = {}

-- Location state
local loc_timezone = "UTC"
local loc_timezones: { string } = { "UTC" }
local loc_clock_24h = false
local loc_weather_city = ""

-- Power state
local PWR_PROFILES = { "power-saver", "balanced", "performance" }
local PWR_PROFILE_LABELS = { "Power Saver", "Balanced", "Performance" }
local PWR_LOCK_CHOICES = {
	{ label = "Never", min = 0, pw = 54 },
	{ label = "2m", min = 2, pw = 42 },
	{ label = "5m", min = 5, pw = 42 },
	{ label = "10m", min = 10, pw = 46 },
	{ label = "15m", min = 15, pw = 46 },
	{ label = "30m", min = 30, pw = 46 },
}
local PWR_SCREEN_CHOICES = {
	{ label = "Never", min = 0, pw = 54 },
	{ label = "5m", min = 5, pw = 42 },
	{ label = "10m", min = 10, pw = 46 },
	{ label = "15m", min = 15, pw = 46 },
	{ label = "30m", min = 30, pw = 46 },
	{ label = "1h", min = 60, pw = 42 },
}
local PWR_SUSPEND_CHOICES = {
	{ label = "Never", min = 0, pw = 54 },
	{ label = "15m", min = 15, pw = 46 },
	{ label = "30m", min = 30, pw = 46 },
	{ label = "1h", min = 60, pw = 42 },
	{ label = "2h", min = 120, pw = 42 },
}
local PWR_HIB_CHOICES = {
	{ label = "Never", min = 0, pw = 54 },
	{ label = "30m", min = 30, pw = 46 },
	{ label = "1h", min = 60, pw = 42 },
	{ label = "2h", min = 120, pw = 42 },
	{ label = "4h", min = 240, pw = 42 },
}
local PWR_LID_CHOICES = {
	{ label = "Ignore", val = "ignore", pw = 66 },
	{ label = "Lock", val = "lock", pw = 58 },
	{ label = "Suspend", val = "suspend", pw = 76 },
	{ label = "Hibernate", val = "hibernate", pw = 84 },
}
local pwr_profile = "balanced"
local pwr_lock_min = 5
local pwr_screen_min = 10
local pwr_suspend_min = 30
local pwr_hibernate_min = 0
local pwr_lid_action = "suspend"

-- Control Bar state
local CB_ALIGN_CHOICES = {
	{ key = "left", label = "Left", pw = 54 },
	{ key = "center", label = "Center", pw = 66 },
	{ key = "right", label = "Right", pw = 58 },
}
local CB_WIDTH_CHOICES = {
	{ key = "fit", label = "Fit", pw = 48 },
	{ key = "percent", label = "Percent", pw = 70 },
	{ key = "pixels", label = "Pixels", pw = 62 },
	{ key = "full", label = "Full", pw = 50 },
}
local cb_state = {
	pinned = true,
	intelligent_autohide = true,
	edge = "bottom",
	align = "center",
	width_mode = "fit",
	width_pct = 60,
	width_px = 720,
	edge_gap = 14,
	window_gap = 4,
	apply_token = 0,
	last_align_sig = "",
	last_modes_sig = "",
}

-- Wallpaper state
type WpItem = { kind: string, path: string, name: string, meta: string, thumb: string }
local wp_folder = ""
local wp_browse_dir = ""
local wp_parent_dir = ""
local wp_crumb = ""
local wp_output_list: { string } = {}
local wp_target_out = "ALL"
local wp_active_map: { [string]: string } = {}
local wp_active_thumbs: { [string]: string } = {}
local wp_gallery: { WpItem } = {}

-- Display state
type OutMode = { width: number, height: number, refresh_rate: number, is_preferred: boolean, is_current: boolean }
type DispDraft = {
	name: string,
	description: string,
	x: number,
	y: number,
	width: number,
	height: number,
	scale: number,
	refresh_rate: number,
	transform: string,
	is_primary: boolean,
	modes: { OutMode },
}
local disp_orig: { DispDraft } = {}
local disp_drafts: { DispDraft } = {}
local disp_sel_idx = 1
local disp_rates_list: { number } = {}
local disp_res_options: { string } = {}
local DISP_ORIENTS = {
	{ value = "normal", label = "Normal" },
	{ value = "90", label = "90°" },
	{ value = "180", label = "180°" },
	{ value = "270", label = "270°" },
}
local DISP_SCALES = { 1.0, 1.25, 1.5, 1.75, 2.0 }
local disp_canvas_scale = 0.1
local disp_drag_state: { idx: number, start_px: number, start_py: number, start_x: number, start_y: number }? = nil

---------------------------------------------------------------------------
-- Tile Grid & Search
---------------------------------------------------------------------------

local function live_subtitle_for(sec: SectionDef): string
	if sec.id == 0 then
		local style_lbl = if state.widget_style == "solid" then "Solid" else "Liquid Glass"
		local scheme_lbl = if state.color_scheme == "light" then "Light" else "Dark"
		return style_lbl .. " · " .. scheme_lbl
	elseif sec.id == 1 then
		return wp_summary
	elseif sec.id == 2 then
		return disp_summary
	elseif sec.id == 3 then
		return apps_summary
	elseif sec.id == 4 then
		return loc_summary
	elseif sec.id == 5 then
		return pwr_summary
	elseif sec.id == 6 then
		return about_summary
	elseif sec.id == 7 then
		return svc_tile_summary
	elseif sec.id == 16 then
		local edge_lbl = if cb_state.edge == "top" then "Top" else "Bottom"
		local w_lbl = if cb_state.width_mode == "percent"
			then string.format("%d%%", cb_state.width_pct)
			elseif cb_state.width_mode == "pixels" then string.format("%dpx", cb_state.width_px)
			elseif cb_state.width_mode == "full" then "Full"
			else "Fit"
		local hide_lbl = if cb_state.pinned
			then "Pinned"
			elseif cb_state.intelligent_autohide then "Smart"
			else "Auto"
		return edge_lbl .. " · " .. w_lbl .. " · " .. hide_lbl
	end
	return sec.default_sub
end

local last_cache_json = ""
local startup_cache_ready = false
local function save_startup_cache()
	if not startup_cache_ready then
		return
	end
	local payload = {
		appearance = state,
		control_bar = {
			pinned = cb_state.pinned,
			intelligent_autohide = cb_state.intelligent_autohide,
			edge = cb_state.edge,
			align = cb_state.align,
			width_mode = cb_state.width_mode,
			width_pct = cb_state.width_pct,
			width_px = cb_state.width_px,
			edge_gap = cb_state.edge_gap,
			window_gap = cb_state.window_gap,
		},
		location = {
			timezone = loc_timezone,
			clock_24h = loc_clock_24h,
			weather_city = loc_weather_city,
		},
		power = {
			profile = pwr_profile,
			lock_min = pwr_lock_min,
			screen_off_min = pwr_screen_min,
			suspend_min = pwr_suspend_min,
			hibernate_min = pwr_hibernate_min,
			lid_action = pwr_lid_action,
		},
		summaries = {
			wp = wp_summary,
			disp = disp_summary,
			about = about_summary,
		},
	}
	local ok_enc, encoded = pcall(json.encode, payload)
	if not ok_enc or encoded == last_cache_json then
		return
	end
	last_cache_json = encoded
	pcall(sys.call, "files.write", STARTUP_CACHE, payload)
end

local last_tiles_sig = ""
local function publish_tiles()
	local q = string.lower(trim(text.search_q or ""))
	local rows = {}
	local sig_parts: { string } = {}
	visible_tile_ids = {}

	for _, sec in SECTIONS do
		local matched = (q == "")
		local match_label: string? = nil

		if not matched then
			if string.find(string.lower(sec.title), q, 1, true) then
				matched = true
			elseif string.find(string.lower(live_subtitle_for(sec)), q, 1, true) then
				matched = true
			else
				for _, kw in sec.keywords do
					if string.find(kw.term, q, 1, true) or string.find(string.lower(kw.label), q, 1, true) then
						matched = true
						match_label = kw.label
						break
					end
				end
			end
		end

		if matched then
			local sub = if match_label then ("Match: " .. match_label) else live_subtitle_for(sec)
			table.insert(visible_tile_ids, sec.id)
			table.insert(rows, {
				key = sec.page,
				icon_id = sec.id,
				title = sec.title,
				subtitle = sub,
				cr = sec.cr,
				cg = sec.cg,
				cb = sec.cb,
				upcoming = sec.upcoming,
			})
			table.insert(sig_parts, sec.page .. "\t" .. sec.title .. "\t" .. sub .. "\t" .. (if sec.upcoming then "1" else "0"))
		end
	end

	local eyebrow = if q == "" then "ALL SETTINGS" else string.format("SEARCH RESULTS (%d)", #rows)
	local sig = eyebrow .. "\n" .. table.concat(sig_parts, "\n")
	if sig == last_tiles_sig then
		return
	end
	last_tiles_sig = sig

	model.tiles = rows
	fact.tile_count = #rows
	text.home_eyebrow = eyebrow
end

local function open_section_by_id(id: number)
	for _, sec in SECTIONS do
		if sec.id == id then
			if sec.upcoming then
				return
			end
			fact.page = sec.page
			text.header_title = sec.title
			return
		end
	end
end

---------------------------------------------------------------------------
-- Appearance Publishing & Backend Persistence
---------------------------------------------------------------------------

local last_swatches_sig = ""
local function publish_swatches()
	local cur_acc = string.lower(state.accent_color)
	local cur_tint = string.lower(state.tint_color)
	local sig = cur_acc .. "|" .. (if state.use_custom_tint then "1" else "0") .. "|" .. cur_tint
	if sig == last_swatches_sig then
		return
	end
	last_swatches_sig = sig

	local acc_rows = {}
	local matched_acc = false
	for _, sw in ACCENT_PRESETS do
		local r, g, b = hex_to_rgb(sw.hex)
		local is_act = (string.lower(sw.hex) == cur_acc)
		if is_act then
			matched_acc = true
		end
		table.insert(acc_rows, {
			key = "acc_" .. sw.hex,
			name = sw.name,
			r = r, g = g, b = b,
			active = is_act,
		})
	end
	if not matched_acc then
		local r, g, b = hex_to_rgb(cur_acc)
		table.insert(acc_rows, {
			key = "acc_custom",
			name = "Wallpaper Accent",
			r = r, g = g, b = b,
			active = true,
		})
	end
	model.accent_swatches = acc_rows

	local tint_rows = {
		{
			key = "tint_none",
			name = "No tint (Clear glass)",
			r = 0, g = 0, b = 0,
			light = false,
			none = true,
			active = (not state.use_custom_tint),
		},
	}
	local matched_tint = false
	for _, sw in TINT_PRESETS do
		local r, g, b = hex_to_rgb(sw.hex)
		local is_act = state.use_custom_tint and (string.lower(sw.hex) == cur_tint)
		if is_act then
			matched_tint = true
		end
		table.insert(tint_rows, {
			key = "tint_" .. sw.hex,
			name = sw.name,
			r = r, g = g, b = b,
			light = (sw.light == true),
			none = false,
			active = is_act,
		})
	end
	if state.use_custom_tint and not matched_tint then
		local r, g, b = hex_to_rgb(cur_tint)
		local luma = 0.299 * r + 0.587 * g + 0.114 * b
		table.insert(tint_rows, {
			key = "tint_custom",
			name = "Wallpaper Tint",
			r = r, g = g, b = b,
			light = (luma > 0.55),
			none = false,
			active = true,
		})
	end
	model.tint_swatches = tint_rows
end

local function sync_appearance_ui()
	fact.is_solid = (state.widget_style == "solid")
	fact.skin = if state.widget_style == "solid" then "classic" else "liquid"
	fact.light_mode = (state.color_scheme == "light")
	fact.dynamic_color = state.dynamic_color
	fact.use_custom_accent = state.use_custom_accent
	fact.use_custom_tint = state.use_custom_tint

	local ar, ag, ab = hex_to_rgb(state.accent_color)
	fact.accent_r = ar
	fact.accent_g = ag
	fact.accent_b = ab
	text.accent_hex = string.upper(state.accent_color)

	local tr, tg, tb = hex_to_rgb(state.tint_color)
	fact.tint_r = tr
	fact.tint_g = tg
	fact.tint_b = tb
	fact.tint_intensity = state.tint_intensity
	fact.tint_intensity_norm = clamp(state.tint_intensity / 90, 0, 1)

	fact.font_size = state.font_size
	fact.font_size_norm = clamp((state.font_size - 8) / 12, 0, 1)

	fact.cursor_size = state.cursor_size
	fact.cursor_size_norm = clamp((state.cursor_size - 16) / 48, 0, 1)

	fact.corner_size = state.corner_size
	fact.corner_norm = clamp(state.corner_size / 28, 0, 1)
	fact.widget_corner_size = state.widget_corner_size
	fact.widget_corner_norm = clamp(state.widget_corner_size / 28, 0, 1)
	fact.corner_override = clamp(state.widget_corner_size - 4, 0, 20)

	fact.gaps = state.gaps
	fact.gaps_norm = clamp(state.gaps / 32, 0, 1)

	fact.border_size = state.border_size
	fact.border_norm = clamp(state.border_size / 6, 0, 1)

	fact.blur_enabled = state.blur_enabled
	fact.blur_intensity = state.blur_intensity
	fact.blur_intensity_norm = clamp(state.blur_intensity / 100, 0, 1)
	fact.blur_noise = state.blur_noise
	fact.blur_noise_norm = clamp(state.blur_noise / 100, 0, 1)
	fact.blur_frost = state.blur_frost
	fact.blur_frost_norm = clamp(state.blur_frost / 100, 0, 1)
	fact.refraction_intensity = state.refraction_intensity
	fact.refraction_norm = clamp(state.refraction_intensity / 100, 0, 1)
	fact.blur_advanced = state.blur_advanced
	fact.blur_passes = state.blur_passes
	fact.blur_passes_norm = clamp((state.blur_passes - 1) / 5, 0, 1)
	fact.blur_offset_norm = clamp((state.blur_offset - 0.5) / 9.5, 0, 1)
	text.blur_offset_label = string.format("%.1f px", state.blur_offset)
	fact.blur_saturation = state.blur_saturation
	fact.blur_saturation_norm = clamp(state.blur_saturation / 200, 0, 1)

	text.font_family_label = if state.font_family ~= "" then state.font_family else "Geist"
	text.cursor_theme_label = if state.cursor_theme ~= "" then state.cursor_theme else "System Default"
	text.icon_theme_label = if state.icon_theme ~= "" then state.icon_theme else "System Default"

	publish_swatches()
	publish_tiles()
end

-- Pages that send their whole state on every change mark each request with
-- this run of Settings and a number that grows, so the helper drops one that
-- reaches it after a newer one (`latest_request` in settings_backend.py) and
-- answers `stale`.
local REQUEST_SESSION = tostring(os.time()) .. "-" .. tostring(math.random(1, 1000000000))
local request_seq = 0
local function in_order(payload: { [string]: any }): { [string]: any }
	request_seq += 1
	payload.session = REQUEST_SESSION
	payload.seq = request_seq
	return payload
end

local apply_token = 0
local function apply_appearance_now()
	save_startup_cache()
	local payload = json.encode(in_order(table.clone(state)))
	run("python3", { BACKEND, "apply-appearance" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if res.stale == true then
					return
				end
				local comp = res.compositor
				if type(comp) == "table" and comp.applied == true then
					if comp.included == false and type(comp.config_file) == "string" and comp.config_file ~= "" then
						fact.comp_needs_include = true
						text.comp_status_text = 'Add `include "' .. basename(comp.config_file) .. '"` to your compositor config'
					else
						fact.comp_needs_include = false
						text.comp_status_text = "Synced live to Pleamar Shell, GTK, and Compositor"
					end
				elseif type(comp) == "table" and type(comp.error) == "string" and comp.error ~= "" then
					fact.comp_needs_include = true
					text.comp_status_text = "Compositor sync failed: " .. comp.error
				end
			end
		end
	end, { input = payload })
end

local function schedule_apply(immediate: boolean?)
	sync_appearance_ui()
	apply_token += 1
	if immediate then
		apply_appearance_now()
		return
	end
	local token = apply_token
	after(APPLY_DEBOUNCE_MS, function()
		if token == apply_token then
			apply_appearance_now()
		end
	end)
end

---------------------------------------------------------------------------
-- Control Bar Publishing & Backend Persistence
---------------------------------------------------------------------------

local function publish_control_bar_ui()
	fact.cb_pinned = cb_state.pinned
	fact.cb_intelligent_autohide = cb_state.intelligent_autohide
	fact.cb_edge_top = (cb_state.edge == "top")
	fact.cb_align_idx = if cb_state.align == "left" then 0 elseif cb_state.align == "right" then 2 else 1

	local mode_idx = 0
	if cb_state.width_mode == "percent" then
		mode_idx = 1
	elseif cb_state.width_mode == "pixels" then
		mode_idx = 2
	elseif cb_state.width_mode == "full" then
		mode_idx = 3
	end
	fact.cb_width_mode = mode_idx
	fact.cb_width_pct = cb_state.width_pct
	fact.cb_width_pct_norm = clamp((cb_state.width_pct - 10) / 90, 0, 1)
	fact.cb_width_px = cb_state.width_px
	fact.cb_width_px_norm = clamp((cb_state.width_px - 360) / 2200, 0, 1)
	fact.cb_edge_gap = cb_state.edge_gap
	fact.cb_edge_gap_norm = clamp(cb_state.edge_gap / 32, 0, 1)
	fact.cb_window_gap = cb_state.window_gap
	fact.cb_window_gap_norm = clamp(cb_state.window_gap / 32, 0, 1)

	if cb_state.pinned then
		local total_res = cb_state.edge_gap + 44 + cb_state.window_gap
		text.cb_spacing_status = string.format(
			"Reserved strip when pinned: %d px (%d px edge + 44 px bar + %d px window)",
			total_res, cb_state.edge_gap, cb_state.window_gap
		)
	else
		text.cb_spacing_status = "Window spacing applies while pinned · currently unpinned (0 px reserved)"
	end

	if cb_state.pinned then
		text.cb_hide_status = "Currently pinned — unpin here or from the Control Bar to use auto-hide"
	elseif cb_state.intelligent_autohide then
		text.cb_hide_status = "Active: bar & notification pill stay visible until overlapped by a window"
	else
		local edge_word = if cb_state.edge == "top" then "top" else "bottom"
		text.cb_hide_status = "Active: always hides until you reach the " .. edge_word .. " edge"
	end

	local edge_tag = if cb_state.edge == "top" then "TOP" else "BOTTOM"
	local align_tag = if cb_state.align == "left" then "LEFT" elseif cb_state.align == "right" then "RIGHT" else "CENTER"
	local mode_tag = if cb_state.width_mode == "percent"
		then string.format("%d%%", cb_state.width_pct)
		elseif cb_state.width_mode == "pixels" then string.format("%dPX", cb_state.width_px)
		elseif cb_state.width_mode == "full" then "FULL"
		else "FIT"
	text.cb_preview_badge = edge_tag .. " · " .. align_tag .. " · " .. mode_tag

	if cb_state.width_mode == "fit" then
		text.cb_width_hint = "Compact natural width around Workspaces, Dock, and status controls"
	elseif cb_state.width_mode == "percent" then
		text.cb_width_hint = "Extra space spreads evenly around the centered dock · clamps per Output"
	elseif cb_state.width_mode == "pixels" then
		text.cb_width_hint = "Fixed pixel target with centered dock · clamps safely per Output"
	elseif cb_state.edge == "top" then
		text.cb_width_hint = string.format("Spans each Output edge-to-edge along the top with %dpx side margins", cb_state.edge_gap)
	else
		text.cb_width_hint = "Spans each Output edge-to-edge while keeping clearance for notifications"
	end

	if cb_state.last_align_sig ~= cb_state.align then
		cb_state.last_align_sig = cb_state.align
		local arows = {}
		for _, opt in CB_ALIGN_CHOICES do
			table.insert(arows, {
				key = "cba_" .. opt.key,
				label = opt.label,
				pw = opt.pw,
				active = (opt.key == cb_state.align),
			})
		end
		model.cb_align_opts = arows
	end

	if cb_state.last_modes_sig ~= cb_state.width_mode then
		cb_state.last_modes_sig = cb_state.width_mode
		local rows = {}
		for _, opt in CB_WIDTH_CHOICES do
			table.insert(rows, {
				key = "cbm_" .. opt.key,
				label = opt.label,
				pw = opt.pw,
				active = (opt.key == cb_state.width_mode),
			})
		end
		model.cb_width_modes = rows
	end

	publish_tiles()
end

local function apply_control_bar_data(d: any)
	if type(d) ~= "table" then
		return
	end
	if type(d.pinned) == "boolean" then
		cb_state.pinned = d.pinned
	end
	if type(d.intelligent_autohide) == "boolean" then
		cb_state.intelligent_autohide = d.intelligent_autohide
	end
	if d.edge == "bottom" or d.edge == "top" then
		cb_state.edge = d.edge
	end
	if d.align == "left" or d.align == "center" or d.align == "right" then
		cb_state.align = d.align
	end
	if d.width_mode == "fit" or d.width_mode == "percent" or d.width_mode == "pixels" or d.width_mode == "full" then
		cb_state.width_mode = d.width_mode
	end
	if type(d.width_pct) == "number" then
		cb_state.width_pct = clamp(round(d.width_pct), 10, 100)
	end
	if type(d.width_px) == "number" then
		cb_state.width_px = clamp(round(d.width_px), 360, 2560)
	end
	if type(d.edge_gap) == "number" then
		cb_state.edge_gap = clamp(round(d.edge_gap), 0, 32)
	end
	if type(d.window_gap) == "number" then
		cb_state.window_gap = clamp(round(d.window_gap), 0, 32)
	end
end

local function load_control_bar()
	pcall(run, "python3", { BACKEND, "control-bar-load" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				apply_control_bar_data(res.control_bar)
				publish_control_bar_ui()
				save_startup_cache()
			end
		end
	end)
end

local function apply_control_bar_now()
	save_startup_cache()
	local payload = json.encode(in_order({
		pinned = cb_state.pinned,
		intelligent_autohide = cb_state.intelligent_autohide,
		edge = cb_state.edge,
		align = cb_state.align,
		width_mode = cb_state.width_mode,
		width_pct = cb_state.width_pct,
		width_px = cb_state.width_px,
		edge_gap = cb_state.edge_gap,
		window_gap = cb_state.window_gap,
	}))
	pcall(run, "python3", { BACKEND, "apply-control-bar" }, function(_out, _code)
	end, { input = payload })
end

local function schedule_apply_control_bar(immediate: boolean?)
	publish_control_bar_ui()
	cb_state.apply_token += 1
	if immediate then
		apply_control_bar_now()
		return
	end
	local token = cb_state.apply_token
	after(APPLY_DEBOUNCE_MS, function()
		if token == cb_state.apply_token then
			apply_control_bar_now()
		end
	end)
end

local function run_dynamic_colors()
	text.dynamic_status = "Extracting palette via matugen…"
	run("python3", { BACKEND, "dynamic-colors", state.color_scheme }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if type(res.accent) == "string" and res.accent ~= "" then
					state.accent_color = res.accent
					state.use_custom_accent = true
				end
				if type(res.tint) == "string" and res.tint ~= "" then
					state.tint_color = res.tint
					state.use_custom_tint = true
				end
				local wp_name = if type(res.wallpaper) == "string" then basename(res.wallpaper) else "wallpaper"
				text.dynamic_status = "Active palette from " .. wp_name
				schedule_apply(true)
				show_hud("Dynamic colors applied")
				return
			elseif ok and type(res) == "table" and type(res.detail) == "string" then
				text.dynamic_status = res.detail
				show_hud(res.detail)
				return
			end
		end
		text.dynamic_status = "Could not extract colors from active wallpaper"
	end)
end

---------------------------------------------------------------------------
-- Picker Modal (Fonts / Cursor Theme / Icon Theme)
---------------------------------------------------------------------------

local function current_picker_source(): ({ string }, string)
	if picker_kind == 0 then
		return installed_fonts, state.font_family
	elseif picker_kind == 1 then
		return installed_cursors, state.cursor_theme
	elseif picker_kind == 2 then
		return installed_icons, state.icon_theme
	elseif picker_kind == 3 then
		local cur = disp_drafts[disp_sel_idx]
		local cur_label = if cur then string.format("%dx%d", cur.width, cur.height) else ""
		return disp_res_options, cur_label
	end
	return {}, ""
end

local function publish_picker_list()
	local q = string.lower(trim(text.picker_query or ""))
	local rows = {}
	picker_filtered = {}
	picker_filtered_vals = {}

	local app_cat = APP_CAT_FOR_PICKER[picker_kind]
	if app_cat then
		local cands = apps_candidates[app_cat] or {}
		local cur = apps_current[app_cat]
		local cur_id = if cur then cur.id else ""
		for _, entry in cands do
			if q == "" or string.find(string.lower(entry.name), q, 1, true) or string.find(string.lower(entry.id), q, 1, true) then
				table.insert(picker_filtered, entry.name)
				table.insert(picker_filtered_vals, entry.id)
				table.insert(rows, {
					key = "pka_" .. entry.id,
					label = entry.name,
					active = (entry.id == cur_id),
				})
				if #rows >= 80 then
					break
				end
			end
		end
		model.picker_items = rows
		fact.picker_count = #rows
		return
	end

	local src: { string } = {}
	local active_val = ""
	if picker_kind == 10 then
		src = loc_timezones
		active_val = loc_timezone
	else
		src, active_val = current_picker_source()
	end
	for _, item in src do
		if q == "" or string.find(string.lower(item), q, 1, true) then
			table.insert(picker_filtered, item)
			table.insert(picker_filtered_vals, item)
			table.insert(rows, {
				key = "pk_" .. item,
				label = item,
				active = (item == active_val),
			})
			if #rows >= 80 then
				break
			end
		end
	end
	model.picker_items = rows
	fact.picker_count = #rows
end

---------------------------------------------------------------------------
-- Wallpaper Logic (`awww`)
---------------------------------------------------------------------------

local function current_wp_path(): string
	if wp_target_out ~= "ALL" then
		return wp_active_map[wp_target_out] or ""
	end
	for _, out_name in wp_output_list do
		if wp_active_map[out_name] and wp_active_map[out_name] ~= "" then
			return wp_active_map[out_name]
		end
	end
	for _, p in wp_active_map do
		if p ~= "" then
			return p
		end
	end
	return ""
end

local function output_pill_width(label: string): number
	return clamp(round(#label * 7.4 + 42), 70, 134)
end

local function publish_wallpaper_ui()
	local out_rows = {
		{ key = "out_ALL", label = "All Screens", pw = output_pill_width("All Screens"), active = (wp_target_out == "ALL") },
	}
	for _, o in wp_output_list do
		table.insert(out_rows, {
			key = "out_" .. o,
			label = o,
			pw = output_pill_width(o),
			active = (wp_target_out == o),
		})
	end
	model.wp_outputs = out_rows

	local active_path = current_wp_path()
	if wp_target_out == "ALL" then
		text.wp_target_eyebrow = "ACTIVE WALLPAPER · ALL SCREENS"
	else
		text.wp_target_eyebrow = "ACTIVE WALLPAPER · " .. wp_target_out
	end

	if active_path ~= "" then
		text.wp_active_name = basename(active_path)
		local thumb = ""
		if wp_target_out ~= "ALL" and wp_active_thumbs[wp_target_out] then
			thumb = wp_active_thumbs[wp_target_out]
		else
			for _, it in wp_gallery do
				if it.kind == "image" and it.path == active_path then
					thumb = it.thumb
					break
				end
			end
			if thumb == "" then
				for _, t in wp_active_thumbs do
					if t ~= "" then
						thumb = t
						break
					end
				end
			end
		end
		if thumb == "" then
			thumb = active_path
		end
		text.wp_active_thumb = thumb
		fact.wp_has_active = true
	else
		text.wp_active_name = "None detected"
		text.wp_active_thumb = ""
		fact.wp_has_active = false
	end

	text.wp_folder_label = if wp_folder ~= "" then wp_folder else "~/Pictures/Wallpapers"

	local g_rows = {}
	local n_dirs = 0
	local n_imgs = 0
	for _, it in wp_gallery do
		local is_dir = (it.kind == "dir")
		if is_dir then n_dirs += 1 else n_imgs += 1 end
		table.insert(g_rows, {
			key = (if is_dir then "dir_" else "wp_") .. it.path,
			name = it.name,
			meta = it.meta,
			is_dir = is_dir,
			has_thumb = (it.thumb ~= ""),
			thumb = it.thumb,
			active = (not is_dir) and (it.path == active_path),
		})
	end
	model.wp_items = g_rows
	fact.wp_item_count = #g_rows

	local crumb_prefix = if wp_crumb ~= "" then wp_crumb else "WALLPAPER GALLERY"
	if n_dirs > 0 and n_imgs > 0 then
		text.wp_gallery_eyebrow = string.format("%s · %d folders, %d images", crumb_prefix, n_dirs, n_imgs)
	elseif n_dirs > 0 then
		text.wp_gallery_eyebrow = string.format("%s · %d folders", crumb_prefix, n_dirs)
	else
		text.wp_gallery_eyebrow = string.format("%s · %d images", crumb_prefix, n_imgs)
	end

	if n_dirs > 0 and n_imgs == 0 then
		wp_summary = string.format("%d folders", n_dirs)
	elseif n_imgs > 0 then
		wp_summary = string.format("%d wallpapers", n_imgs)
	else
		wp_summary = "Folder & per-Output picker"
	end
	publish_tiles()
	save_startup_cache()
end

local wp_load_seq = 0
local function load_wallpapers(explicit_root: string?, explicit_browse: string?)
	wp_load_seq += 1
	local seq = wp_load_seq
	fact.wp_loading = true
	text.wp_empty_msg = "Scanning folder…"
	local cmd_args = { BACKEND, "wallpapers-list" }
	if explicit_root and explicit_root ~= "" then
		table.insert(cmd_args, explicit_root)
		if explicit_browse and explicit_browse ~= "" then
			table.insert(cmd_args, explicit_browse)
		end
	elseif explicit_browse and explicit_browse ~= "" then
		table.insert(cmd_args, wp_folder)
		table.insert(cmd_args, explicit_browse)
	end
	run("python3", cmd_args, function(out, code)
		if seq ~= wp_load_seq then
			return
		end
		fact.wp_loading = false
		if code ~= 0 or not out or out == "" then
			text.wp_empty_msg = "Could not scan wallpaper folder"
			return
		end
		local ok, d = pcall(json.decode, out)
		if not ok or type(d) ~= "table" or d.ok ~= true then
			text.wp_empty_msg = "Could not read wallpapers"
			return
		end
		wp_folder = tostring(d.folder or "")
		wp_browse_dir = tostring(d.browse_dir or wp_folder)
		wp_parent_dir = tostring(d.parent_dir or wp_folder)
		wp_crumb = tostring(d.crumb or "")
		fact.wp_can_up = (d.can_up == true)

		wp_output_list = {}
		if type(d.outputs) == "table" then
			for _, o in d.outputs do
				if type(o) == "string" and o ~= "" then
					table.insert(wp_output_list, o)
				end
			end
		end
		wp_active_map = {}
		if type(d.active) == "table" then
			for k, v in d.active do
				if type(k) == "string" and type(v) == "string" then
					wp_active_map[k] = v
				end
			end
		end
		wp_active_thumbs = {}
		if type(d.active_thumbs) == "table" then
			for k, v in d.active_thumbs do
				if type(k) == "string" and type(v) == "string" then
					wp_active_thumbs[k] = v
				end
			end
		end
		wp_gallery = {}
		if type(d.items) == "table" then
			for _, it in d.items do
				if type(it) == "table" and type(it.path) == "string" then
					table.insert(wp_gallery, {
						kind = tostring(it.kind or "image"),
						path = it.path,
						name = tostring(it.name or basename(it.path)),
						meta = tostring(it.meta or ""),
						thumb = tostring(it.thumb or ""),
					})
				end
			end
		end
		if d.folder_exists == false then
			text.wp_empty_msg = "Folder does not exist yet"
		elseif #wp_gallery == 0 then
			text.wp_empty_msg = "No folders or images found here"
		end
		if not d.awww_available then
			text.wp_status_note = "awww not found"
		elseif d.awww_running then
			text.wp_status_note = "awww active"
		else
			text.wp_status_note = "awww idle (auto-starts)"
		end
		publish_wallpaper_ui()
	end)
end

local function apply_wallpaper(path: string)
	local target = wp_target_out
	run("python3", { BACKEND, "wallpaper-set", target, path }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if type(res.active) == "table" then
					wp_active_map = res.active
				end
				if target ~= "ALL" and type(res.thumb) == "string" then
					wp_active_thumbs[target] = res.thumb
				elseif type(res.thumb) == "string" then
					for _, o in wp_output_list do
						wp_active_thumbs[o] = res.thumb
					end
				end
				publish_wallpaper_ui()
				show_hud("Wallpaper applied: " .. basename(path))
				if state.dynamic_color then
					run_dynamic_colors()
				end
				return
			elseif ok and type(res) == "table" and type(res.detail) == "string" then
				show_hud(res.detail)
				return
			end
		end
		show_hud("Could not apply wallpaper")
	end)
end

---------------------------------------------------------------------------
-- Display Arranger & Inspector Logic (`saturnctl`)
---------------------------------------------------------------------------

local function clone_draft(src: DispDraft): DispDraft
	return {
		name = src.name,
		description = src.description,
		x = src.x,
		y = src.y,
		width = src.width,
		height = src.height,
		scale = src.scale,
		refresh_rate = src.refresh_rate,
		transform = src.transform,
		is_primary = src.is_primary,
		modes = src.modes,
	}
end

local function logical_size(d: DispDraft): (number, number)
	local sc = if d.scale > 0 then d.scale else 1.0
	local lw = round(d.width / sc)
	local lh = round(d.height / sc)
	if d.transform == "90" or d.transform == "270" or d.transform == "flipped-90" or d.transform == "flipped-270" then
		return lh, lw
	end
	return lw, lh
end

local function check_disp_dirty()
	if #disp_drafts ~= #disp_orig then
		fact.disp_dirty = true
		return
	end
	for i, d in disp_drafts do
		local o = disp_orig[i]
		if d.x ~= o.x or d.y ~= o.y or d.width ~= o.width or d.height ~= o.height
			or math.abs(d.refresh_rate - o.refresh_rate) > 0.05
			or math.abs(d.scale - o.scale) > 0.01
			or d.transform ~= o.transform
			or d.is_primary ~= o.is_primary then
			fact.disp_dirty = true
			return
		end
	end
	fact.disp_dirty = false
end

local function publish_display_ui()
	fact.disp_count = #disp_drafts
	if #disp_drafts == 0 then
		model.disp_outputs = {}
		model.disp_rates = {}
		model.disp_orientations = {}
		model.disp_scales = {}
		fact.disp_dirty = false
		return
	end

	disp_sel_idx = clamp(disp_sel_idx, 1, #disp_drafts)
	local canvas_w = math.min(win_w - 56, 780) - 36
	local canvas_h = 164

	local min_x, min_y = math.huge, math.huge
	local max_x, max_y = -math.huge, -math.huge
	for _, d in disp_drafts do
		local lw, lh = logical_size(d)
		if d.x < min_x then min_x = d.x end
		if d.y < min_y then min_y = d.y end
		if d.x + lw > max_x then max_x = d.x + lw end
		if d.y + lh > max_y then max_y = d.y + lh end
	end
	local span_w = math.max(max_x - min_x, 640)
	local span_h = math.max(max_y - min_y, 360)
	local pad = 18
	local s = math.min((canvas_w - pad * 2) / span_w, (canvas_h - pad * 2) / span_h)
	s = clamp(s, 0.025, 0.14)
	disp_canvas_scale = s

	local draw_w = span_w * s
	local draw_h = span_h * s
	local off_x = (canvas_w - draw_w) / 2 - min_x * s
	local off_y = (canvas_h - draw_h) / 2 - min_y * s

	local out_rows = {}
	for i, d in disp_drafts do
		local lw, lh = logical_size(d)
		local cw = math.max(round(lw * s), 68)
		local ch = math.max(round(lh * s), 44)
		local cx = round(off_x + d.x * s)
		local cy = round(off_y + d.y * s)
		local hz_str = if d.refresh_rate > 0 then string.format("%.0fHz", d.refresh_rate) else ""
		table.insert(out_rows, {
			key = "disp_" .. d.name,
			name = d.name,
			meta = string.format("%dx%d %s", d.width, d.height, hz_str),
			cx = cx,
			cy = cy,
			cw = cw,
			ch = ch,
			selected = (i == disp_sel_idx),
			is_primary = d.is_primary,
		})
	end
	model.disp_outputs = out_rows

	local sel = disp_drafts[disp_sel_idx]
	local slw, slh = logical_size(sel)
	text.disp_sel_name = sel.name
	local desc_part = if sel.description ~= "" then (sel.description .. " · ") else ""
	text.disp_sel_desc = string.format("%sLogical %dx%d · Pos %d, %d", desc_part, slw, slh, sel.x, sel.y)
	text.disp_sel_res = string.format("%dx%d", sel.width, sel.height)
	fact.disp_sel_primary = sel.is_primary

	local seen_res: { [string]: boolean } = {}
	local res_pairs: { { label: string, area: number } } = {}
	for _, m in sel.modes do
		local lbl = string.format("%dx%d", m.width, m.height)
		if not seen_res[lbl] then
			seen_res[lbl] = true
			table.insert(res_pairs, { label = lbl, area = m.width * m.height })
		end
	end
	table.sort(res_pairs, function(a, b) return a.area > b.area end)
	disp_res_options = {}
	for _, rp in res_pairs do
		table.insert(disp_res_options, rp.label)
	end
	if #disp_res_options == 0 then
		table.insert(disp_res_options, string.format("%dx%d", sel.width, sel.height))
	end

	local rates: { number } = {}
	for _, m in sel.modes do
		if m.width == sel.width and m.height == sel.height and m.refresh_rate > 0 then
			local dup = false
			for _, ex in rates do
				if math.abs(ex - m.refresh_rate) < 0.2 then
					dup = true
					break
				end
			end
			if not dup then
				table.insert(rates, m.refresh_rate)
			end
		end
	end
	if #rates == 0 and sel.refresh_rate > 0 then
		table.insert(rates, sel.refresh_rate)
	end
	table.sort(rates, function(a, b) return a > b end)
	disp_rates_list = {}
	local rate_rows = {}
	for i, hz in rates do
		if i > 6 then break end
		table.insert(disp_rates_list, hz)
		table.insert(rate_rows, {
			key = string.format("hz_%d", i),
			label = string.format("%.0f Hz", hz),
			active = (math.abs(hz - sel.refresh_rate) < 0.5),
		})
	end
	model.disp_rates = rate_rows

	local ori_rows = {}
	for _, o in DISP_ORIENTS do
		table.insert(ori_rows, {
			key = "ori_" .. o.value,
			label = o.label,
			active = (sel.transform == o.value),
		})
	end
	model.disp_orientations = ori_rows

	local sc_rows = {}
	for _, sc in DISP_SCALES do
		table.insert(sc_rows, {
			key = string.format("sc_%.2f", sc),
			label = string.format("%gx", sc),
			active = (math.abs(sel.scale - sc) < 0.04),
		})
	end
	model.disp_scales = sc_rows

	check_disp_dirty()
	if fact.disp_dirty and not fact.disp_needs_include then
		text.disp_status_text = "Unsaved layout changes — click Apply to commit"
	elseif not fact.disp_needs_include then
		text.disp_status_text = "Drag displays to arrange, or pick mode & orientation"
	end

	if #disp_drafts == 1 then
		disp_summary = string.format("1 display · %s", disp_drafts[1].name)
	else
		disp_summary = string.format("%d displays connected", #disp_drafts)
	end
	publish_tiles()
	save_startup_cache()
end

local function load_outputs()
	text.disp_empty_msg = "Querying displays via saturnctl…"
	run("python3", { BACKEND, "outputs-list" }, function(out, code)
		if code ~= 0 or not out or out == "" then
			text.disp_empty_msg = "Could not query displays from saturnctl"
			return
		end
		local ok, res = pcall(json.decode, out)
		if not ok or type(res) ~= "table" or res.ok ~= true or type(res.outputs) ~= "table" then
			text.disp_empty_msg = tostring((type(res) == "table" and res.detail) or "saturnctl daemon unavailable")
			return
		end
		disp_orig = {}
		disp_drafts = {}
		for _, raw in res.outputs do
			if type(raw) == "table" and type(raw.name) == "string" then
				local modes: { OutMode } = {}
				local cur_w = tonumber(raw.width) or 1920
				local cur_h = tonumber(raw.height) or 1080
				local cur_hz = tonumber(raw.refresh_rate) or 60
				if type(raw.modes) == "table" then
					for _, rm in raw.modes do
						if type(rm) == "table" then
							local mw = tonumber(rm.width) or 0
							local mh = tonumber(rm.height) or 0
							local mhz = tonumber(rm.refresh_rate) or 0
							local is_cur = (rm.is_current == true)
							if is_cur and mw > 0 and mh > 0 then
								cur_w = mw
								cur_h = mh
								if mhz > 0 then cur_hz = mhz end
							end
							if mw > 0 and mh > 0 then
								table.insert(modes, {
									width = mw,
									height = mh,
									refresh_rate = mhz,
									is_preferred = (rm.is_preferred == true),
									is_current = is_cur,
								})
							end
						end
					end
				end
				local entry: DispDraft = {
					name = raw.name,
					description = tostring(raw.description or ""),
					x = tonumber(raw.x) or 0,
					y = tonumber(raw.y) or 0,
					width = cur_w,
					height = cur_h,
					scale = tonumber(raw.scale) or 1.0,
					refresh_rate = cur_hz,
					transform = tostring(raw.transform or "normal"),
					is_primary = (raw.is_primary == true),
					modes = modes,
				}
				table.insert(disp_orig, clone_draft(entry))
				table.insert(disp_drafts, clone_draft(entry))
			end
		end
		if #disp_drafts == 0 then
			text.disp_empty_msg = "No active displays reported"
		end
		fact.disp_needs_include = false
		publish_display_ui()
	end)
end

local function snap_output_pos(idx: number, nx: number, ny: number): (number, number)
	local me = disp_drafts[idx]
	local mw, mh = logical_size(me)
	local snap_dist = 90
	local best_x, best_y = nx, ny
	local best_dx, best_dy = snap_dist + 1, snap_dist + 1

	for j, other in disp_drafts do
		if j ~= idx then
			local ow, oh = logical_size(other)
			local x_cands = { other.x + ow, other.x - mw, other.x, other.x + ow - mw }
			for _, cx in x_cands do
				local d = math.abs(nx - cx)
				if d < best_dx then
					best_dx = d
					best_x = cx
				end
			end
			local y_cands = { other.y + oh, other.y - mh, other.y, other.y + oh - mh }
			for _, cy in y_cands do
				local d = math.abs(ny - cy)
				if d < best_dy then
					best_dy = d
					best_y = cy
				end
			end
		end
	end
	return round(best_x), round(best_y)
end

---------------------------------------------------------------------------
-- About Data Loader
---------------------------------------------------------------------------

local function load_about()
	run("python3", { BACKEND, "about" }, function(out, code)
		if code ~= 0 or not out or out == "" then
			return
		end
		local ok, d = pcall(json.decode, out)
		if not ok or type(d) ~= "table" or d.ok ~= true then
			return
		end

		local distro = tostring(d.distro or "Linux")
		local host = tostring(d.hostname or "")
		local kernel = tostring(d.kernel or "")
		local arch = tostring(d.arch or "")
		local comp = tostring(d.compositor or "unknown")

		text.about_distro = distro
		text.about_subtitle = string.format("%s · Kernel %s · %s", host, kernel, arch)
		text.about_compositor = comp
		text.about_shell = tostring(d.shell or "Pleamar Shell")
		text.about_uptime = tostring(d.uptime or "—")
		text.about_cpu = tostring(d.cpu or "Unknown")
		text.about_gpu = tostring(d.gpu or "Unknown")
		text.about_ram = tostring(d.ram or "Unknown")
		text.about_storage = tostring(d.storage or "Unknown")
		fact.about_ram_pct = tonumber(d.ram_pct) or 0
		fact.about_storage_pct = tonumber(d.storage_pct) or 0

		local pkgs = d.packages
		if type(pkgs) == "table" then
			local tot = tonumber(pkgs.total) or -1
			local mgr = tostring(pkgs.manager or "")
			if tot >= 0 then
				text.about_pkgs = if mgr ~= "" then (format_int(tot) .. " (" .. mgr .. ")") else format_int(tot)
			else
				text.about_pkgs = "Unavailable"
			end
			local is_arch = (pkgs.is_arch == true) and ((tonumber(pkgs.aur) or -1) >= 0)
			local is_nix = (pkgs.is_nixos == true) and ((tonumber(pkgs.nix_derivations) or -1) >= 0)
			fact.about_is_arch = is_arch
			fact.about_is_nixos = is_nix
			if is_arch then
				text.about_aur = format_int(tonumber(pkgs.aur) or 0)
			end
			if is_nix then
				text.about_nix = format_int(tonumber(pkgs.nix_derivations) or 0)
			end
		end

		about_summary = distro .. " · " .. comp
		publish_tiles()
		save_startup_cache()
	end)
end

local function check_updates_async()
	if fact.updates_checking then
		return
	end
	fact.updates_checking = true
	text.about_updates = "Checking…"
	run("python3", { BACKEND, "check-updates" }, function(out, code)
		fact.updates_checking = false
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				local n = tonumber(res.count) or 0
				fact.about_has_updates = (n > 0)
				text.about_updates = tostring(res.label or "Up to date")
				return
			end
		end
		fact.about_has_updates = false
		text.about_updates = "Unavailable"
	end)
end

---------------------------------------------------------------------------
-- Default Applications (`xdg-mime` / `xdg-settings`)
---------------------------------------------------------------------------

local function publish_apps_ui()
	local function lbl(cat: string): string
		local e = apps_current[cat]
		if e and e.name ~= "" then
			return e.name
		end
		return "Not set"
	end
	text.app_browser_label = lbl("browser")
	text.app_files_label = lbl("files")
	text.app_terminal_label = lbl("terminal")
	text.app_editor_label = lbl("editor")
	text.app_image_label = lbl("image")
	text.app_video_label = lbl("video")

	local br = lbl("browser")
	if br ~= "Not set" then
		apps_summary = br .. " · " .. lbl("files")
		publish_tiles()
	end
end

local function load_apps()
	run("python3", { BACKEND, "apps-list" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				apps_current = {}
				if type(res.current) == "table" then
					for cat, entry in res.current do
						if type(entry) == "table" then
							apps_current[cat] = {
								id = tostring(entry.id or ""),
								name = tostring(entry.name or "Not set"),
							}
						end
					end
				end
				apps_candidates = {}
				if type(res.candidates) == "table" then
					for cat, arr in res.candidates do
						local list: { AppEntry } = {}
						if type(arr) == "table" then
							for _, item in arr do
								if type(item) == "table" and type(item.id) == "string" then
									table.insert(list, {
										id = item.id,
										name = tostring(item.name or item.id),
									})
								end
							end
						end
						apps_candidates[cat] = list
					end
				end
				if res.xdg_available == false then
					text.apps_status_text = "xdg-mime / xdg-settings not found in PATH"
				else
					text.apps_status_text = "Managed via xdg-settings, xdg-mime and xdg-terminals.list"
				end
				publish_apps_ui()
				return
			end
		end
		text.apps_status_text = "Could not scan installed applications"
	end)
end

local function set_default_app(cat: string, desktop_id: string, display_name: string)
	apps_current[cat] = { id = desktop_id, name = display_name }
	publish_apps_ui()
	run("python3", { BACKEND, "app-set", cat, desktop_id }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				apps_current[cat] = {
					id = tostring(res.id or desktop_id),
					name = tostring(res.name or display_name),
				}
				publish_apps_ui()
				text.apps_status_text = "Updated default handler to " .. apps_current[cat].name
				show_hud("Default updated: " .. apps_current[cat].name)
				return
			elseif ok and type(res) == "table" and type(res.detail) == "string" then
				text.apps_status_text = res.detail
				show_hud(res.detail)
				return
			end
		end
		show_hud("Could not update default app")
	end)
end

---------------------------------------------------------------------------
-- Location (Timezone, Clock Format, Weather City)
---------------------------------------------------------------------------

local function publish_location_ui()
	fact.clock_24h = loc_clock_24h
	text.loc_tz_label = if loc_timezone ~= "" then loc_timezone else "UTC"
	local fmt_lbl = if loc_clock_24h then "24-hour" else "12-hour"
	local tz_short = string.match(loc_timezone, "([^/]+)$") or loc_timezone
	tz_short = string.gsub(tz_short, "_", " ")
	loc_summary = tz_short .. " · " .. fmt_lbl
	publish_tiles()
	save_startup_cache()
end

local function load_location()
	run("python3", { BACKEND, "location-load" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if type(res.timezone) == "string" and res.timezone ~= "" then
					loc_timezone = res.timezone
				end
				if type(res.timezones) == "table" and #res.timezones > 0 then
					loc_timezones = res.timezones
				end
				if type(res.clock_24h) == "boolean" then
					loc_clock_24h = res.clock_24h
				end
				if type(res.weather_city) == "string" then
					loc_weather_city = res.weather_city
					text.weather_input = res.weather_city
				end
				publish_location_ui()
				return
			end
		end
		text.loc_status_text = "Could not query timezone settings"
	end)
end

local function apply_location(patch: { [string]: any }, toast_msg: string)
	local payload = json.encode(patch)
	run("python3", { BACKEND, "location-apply" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if type(res.timezone) == "string" and res.timezone ~= "" then
					loc_timezone = res.timezone
				end
				if type(res.clock_24h) == "boolean" then
					loc_clock_24h = res.clock_24h
				end
				if type(res.weather_city) == "string" then
					loc_weather_city = res.weather_city
				end
				publish_location_ui()
				if res.tz_applied == false and type(res.tz_error) == "string" and res.tz_error ~= "" then
					text.loc_status_text = "Timezone: " .. res.tz_error
					show_hud("Timezone change requires authorization")
				else
					text.loc_status_text = "Synced to Pleamar Shell clock and system settings"
					show_hud(toast_msg)
				end
				return
			end
		end
		show_hud("Could not apply location setting")
	end, { input = payload })
end

---------------------------------------------------------------------------
-- Power Management (`powerprofilesctl` + idle daemon config)
---------------------------------------------------------------------------

-- With no screen locker, the idle config locks nothing (settings_backend.py,
-- write_idle_config): say so rather than let the timeout look like a lock.
local NO_LOCKER = "No screen locker found (hyprlock, swaylock or gtklock): the screen won't lock"

local function profile_to_idx(name: string): number
	if name == "power-saver" then
		return 0
	elseif name == "performance" then
		return 2
	end
	return 1
end

local function publish_power_ui()
	local idx = profile_to_idx(pwr_profile)
	fact.pwr_profile_idx = idx

	local lock_rows = {}
	for _, c in PWR_LOCK_CHOICES do
		table.insert(lock_rows, { key = "lk_" .. c.min, label = c.label, pw = c.pw, active = (pwr_lock_min == c.min) })
	end
	model.pwr_lock_opts = lock_rows

	local scr_rows = {}
	for _, c in PWR_SCREEN_CHOICES do
		table.insert(scr_rows, { key = "sc_" .. c.min, label = c.label, pw = c.pw, active = (pwr_screen_min == c.min) })
	end
	model.pwr_screen_opts = scr_rows

	local sus_rows = {}
	for _, c in PWR_SUSPEND_CHOICES do
		table.insert(sus_rows, { key = "su_" .. c.min, label = c.label, pw = c.pw, active = (pwr_suspend_min == c.min) })
	end
	model.pwr_suspend_opts = sus_rows

	local hib_rows = {}
	for _, c in PWR_HIB_CHOICES do
		table.insert(hib_rows, { key = "hb_" .. c.min, label = c.label, pw = c.pw, active = (pwr_hibernate_min == c.min) })
	end
	model.pwr_hib_opts = hib_rows

	local lid_rows = {}
	for _, c in PWR_LID_CHOICES do
		table.insert(lid_rows, { key = "ld_" .. c.val, label = c.label, pw = c.pw, active = (pwr_lid_action == c.val) })
	end
	model.pwr_lid_opts = lid_rows

	local pf_lbl = PWR_PROFILE_LABELS[idx + 1] or "Balanced"
	local sleep_lbl = if pwr_suspend_min > 0 then string.format("Sleep %dm", pwr_suspend_min) else "Never sleep"
	pwr_summary = pf_lbl .. " · " .. sleep_lbl
	publish_tiles()
	save_startup_cache()
end

local function load_power()
	run("python3", { BACKEND, "power-load" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if type(res.profile) == "string" and res.profile ~= "" then
					pwr_profile = res.profile
				end
				if type(res.lock_min) == "number" then pwr_lock_min = res.lock_min end
				if type(res.screen_off_min) == "number" then pwr_screen_min = res.screen_off_min end
				if type(res.suspend_min) == "number" then pwr_suspend_min = res.suspend_min end
				if type(res.hibernate_min) == "number" then pwr_hibernate_min = res.hibernate_min end
				if type(res.lid_action) == "string" and res.lid_action ~= "" then pwr_lid_action = res.lid_action end

				if res.ppd_available == true then
					text.pwr_ppd_status = "Active profile: " .. pwr_profile .. " (via powerprofilesctl)"
				else
					local err = if type(res.ppd_error) == "string" and res.ppd_error ~= "" then res.ppd_error else "power-profiles-daemon unavailable"
					text.pwr_ppd_status = err
				end
				local daemon = tostring(res.idle_daemon or "")
				if daemon ~= "" and daemon ~= "none" and res.locker == "" then
					text.pwr_idle_status = NO_LOCKER
				elseif daemon ~= "" then
					text.pwr_idle_status = "Idle daemon detected: " .. daemon
				else
					text.pwr_idle_status = "Saved to ~/.config/saturn/settings.json"
				end
				publish_power_ui()
				return
			end
		end
		text.pwr_ppd_status = "Could not query power settings"
	end)
end

local function apply_power_idle()
	publish_power_ui()
	local payload = json.encode(in_order({
		lock_min = pwr_lock_min,
		screen_off_min = pwr_screen_min,
		suspend_min = pwr_suspend_min,
		hibernate_min = pwr_hibernate_min,
		lid_action = pwr_lid_action,
	}))
	run("python3", { BACKEND, "power-apply-idle" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if res.stale == true then
					return
				end
				local cfg = tostring(res.config_file or "")
				if res.idle_daemon ~= "none" and res.locker == "" then
					text.pwr_idle_status = NO_LOCKER
				elseif cfg ~= "" then
					text.pwr_idle_status = "Synced to " .. cfg
				else
					text.pwr_idle_status = "Idle timeouts saved"
				end
				show_hud("Power schedule updated")
				return
			end
		end
		show_hud("Could not save power schedule")
	end, { input = payload })
end

---------------------------------------------------------------------------
-- Services (systemd) Management
---------------------------------------------------------------------------

type ServiceUnit = {
	name: string,
	short_name: string,
	unit_type: string,
	file_state: string,
	preset: string,
	enabled: boolean,
	can_toggle: boolean,
	active_state: string,
	sub_state: string,
	description: string,
}

local SVC_WINDOW_SIZE = 28
local SVC_TYPE_MAP: { [number]: string } = {
	[1] = "service",
	[2] = "timer",
	[3] = "socket",
	[4] = "mount",
	[5] = "path",
}
local SVC_ACTION_MAP: { [number]: string } = {
	[0] = "start",
	[1] = "stop",
	[2] = "restart",
	[3] = "enable",
	[4] = "disable",
}

local svc_scope = "user"
local svc_type_filter = 0
local svc_state_filter = 0
local svc_all_units: { ServiceUnit } = {}
local svc_filtered: { ServiceUnit } = {}
local svc_first = 0
local svc_load_token = 0
local svc_detail_token = 0
local svc_detail_unit = ""
local svc_detail_scope = "user"
local svc_loaded_once = false

local function svc_state_code(active_state: string): number
	if active_state == "active" then
		return 1
	elseif active_state == "failed" then
		return 2
	elseif active_state == "activating" or active_state == "deactivating" or active_state == "reloading" then
		return 3
	end
	return 0
end

local function update_svc_summary()
	local running_n = 0
	local enabled_n = 0
	local failed_n = 0
	for _, u in svc_all_units do
		if u.active_state == "active" then
			running_n += 1
		end
		if u.enabled then
			enabled_n += 1
		end
		if u.active_state == "failed" then
			failed_n += 1
		end
	end
	local total_n = #svc_all_units
	local shown_n = #svc_filtered
	local prefix = if shown_n ~= total_n then tostring(shown_n) .. "/" .. tostring(total_n) else tostring(total_n)
	local s = prefix .. " units · " .. tostring(running_n) .. " active · " .. tostring(enabled_n) .. " enabled"
	if failed_n > 0 then
		s ..= " · " .. tostring(failed_n) .. " failed"
	end
	text.svc_summary = s
	if total_n > 0 then
		svc_tile_summary = tostring(running_n) .. " active · " .. tostring(enabled_n) .. " enabled"
		if fact.page == "home" then
			publish_tiles()
		end
	end
end

local function publish_services_slice(first_idx: number)
	local total = #svc_filtered
	local max_first = math.max(0, total - 1)
	local start0 = clamp(math.floor(first_idx), 0, max_first)
	svc_first = start0

	local rows = {}
	local scope_lbl = if svc_scope == "system" then "System" else "User"
	local end_idx = math.min(total, start0 + SVC_WINDOW_SIZE)
	for idx = start0 + 1, end_idx do
		local u = svc_filtered[idx]
		local state_desc = u.active_state
		if u.sub_state ~= "" and u.sub_state ~= u.active_state then
			state_desc ..= " (" .. u.sub_state .. ")"
		end
		local sub: string
		if u.description ~= "" then
			sub = u.description .. " · " .. state_desc
		else
			sub = scope_lbl .. " " .. u.unit_type .. " · " .. state_desc
		end
		local tlbl = (if u.enabled then "Disable " else "Enable ") .. u.name
		table.insert(rows, {
			name = u.name,
			short_name = u.short_name,
			type_tag = u.unit_type,
			subtitle = sub,
			file_state = u.file_state,
			toggle_label = tlbl,
			state_code = svc_state_code(u.active_state),
			enabled = u.enabled,
			can_toggle = u.can_toggle,
		})
	end
	model.svc_items = rows
end

local function apply_services_filter(reset_scroll: boolean)
	local q = string.lower(trim(text.svc_query or ""))
	fact.svc_has_query = (q ~= "")
	local want_type = SVC_TYPE_MAP[svc_type_filter]

	svc_filtered = {}
	for _, u in svc_all_units do
		local ok = true
		if want_type and u.unit_type ~= want_type then
			ok = false
		end
		if ok then
			if svc_state_filter == 1 and u.active_state ~= "active" then
				ok = false
			elseif svc_state_filter == 2 and not u.enabled then
				ok = false
			elseif svc_state_filter == 3 and (u.enabled or u.active_state == "active") then
				ok = false
			elseif svc_state_filter == 4 and u.active_state ~= "failed" then
				ok = false
			end
		end
		if ok and q ~= "" then
			local hay = string.lower(u.name .. " " .. u.description .. " " .. u.file_state .. " " .. u.active_state)
			if not string.find(hay, q, 1, true) then
				ok = false
			end
		end
		if ok then
			table.insert(svc_filtered, u)
		end
	end

	fact.svc_filtered_count = #svc_filtered
	fact["svc_list.total"] = #svc_filtered
	if #svc_filtered == 0 and not fact.svc_loading then
		if #svc_all_units == 0 then
			text.svc_empty_msg = "No systemd units found"
			text.svc_empty_hint = "Try switching between User and System scope or clicking Refresh"
		else
			text.svc_empty_msg = "No units match your filters"
			text.svc_empty_hint = "Try clearing the search query or selecting All types/states"
		end
	end

	if reset_scroll then
		svc_first = 0
		fact.svc_scroll_rev = (tonumber(fact.svc_scroll_rev) or 0) + 1
	end
	update_svc_summary()
	publish_services_slice(svc_first)
end

local function load_services(target_scope: string?, notify: boolean?)
	local sc = target_scope or svc_scope
	if sc ~= "user" and sc ~= "system" then
		sc = "user"
	end
	svc_scope = sc
	fact.svc_scope_sys = (sc == "system")
	svc_load_token += 1
	local token = svc_load_token
	fact.svc_loading = true
	text.svc_summary = "Loading " .. sc .. " units…"

	run("python3", { BACKEND, "services-list", sc }, function(out, code)
		if token ~= svc_load_token then
			return
		end
		fact.svc_loading = false
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true and type(res.units) == "table" then
				local parsed: { ServiceUnit } = {}
				for _, raw in res.units do
					if type(raw) == "table" and type(raw.name) == "string" then
						table.insert(parsed, {
							name = raw.name,
							short_name = tostring(raw.short_name or raw.name),
							unit_type = tostring(raw.unit_type or "service"),
							file_state = tostring(raw.file_state or "unknown"),
							preset = tostring(raw.preset or ""),
							enabled = raw.enabled == true,
							can_toggle = raw.can_toggle == true,
							active_state = tostring(raw.active_state or "inactive"),
							sub_state = tostring(raw.sub_state or "dead"),
							description = tostring(raw.description or ""),
						})
					end
				end
				svc_all_units = parsed
				svc_loaded_once = true
				apply_services_filter(true)
				if notify then
					show_hud("Reloaded " .. tostring(#parsed) .. " " .. sc .. " units")
				end
				return
			elseif ok and type(res) == "table" then
				svc_all_units = {}
				svc_filtered = {}
				fact.svc_filtered_count = 0
				fact["svc_list.total"] = 0
				model.svc_items = {}
				text.svc_summary = "systemd unavailable"
				text.svc_empty_msg = "Unable to query systemd (" .. sc .. ")"
				text.svc_empty_hint = tostring(res.detail or "Ensure systemd is running for this scope")
				return
			end
		end
		svc_all_units = {}
		svc_filtered = {}
		fact.svc_filtered_count = 0
		fact["svc_list.total"] = 0
		model.svc_items = {}
		text.svc_summary = "Failed to query units"
		text.svc_empty_msg = "Could not load systemd units"
		text.svc_empty_hint = "Click Refresh to retry"
	end)
end

local function load_service_detail(scope: string, unit: string, reset_tab: boolean?)
	svc_detail_unit = unit
	svc_detail_scope = scope
	svc_detail_token += 1
	local token = svc_detail_token

	text.svc_d_name = unit
	text.svc_d_scope_label = if scope == "system" then "System" else "User"
	if reset_tab then
		fact.svc_d_tab = 0
		fact.svc_detail_rev = (tonumber(fact.svc_detail_rev) or 0) + 1
	end
	fact.svc_d_loading = true
	fact.svc_detail_open = true

	run("python3", { BACKEND, "service-detail", scope, unit }, function(out, code)
		if token ~= svc_detail_token then
			return
		end
		fact.svc_d_loading = false
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				local active_s = tostring(res.active_state or "inactive")
				local sub_s = tostring(res.sub_state or "dead")
				local active_lbl = if sub_s ~= "" and sub_s ~= active_s then (active_s .. " (" .. sub_s .. ")") else active_s
				text.svc_d_name = tostring(res.unit or unit)
				text.svc_d_desc = tostring(res.description or unit)
				text.svc_d_active_text = active_lbl
				text.svc_d_file_state = tostring(res.file_state or "unknown")
				text.svc_d_pid = tostring(res.pid or "—")
				text.svc_d_mem = tostring(res.memory or "—")
				text.svc_d_since = tostring(res.since or "—")
				text.svc_d_exec = tostring(res.exec_start or "—")
				text.svc_d_path = tostring(res.fragment_path or "—")
				text.svc_d_dropins = tostring(res.dropins or "—")
				text.svc_d_deps = tostring(res.deps or "—")
				text.svc_d_code = tostring(res.unit_file or "")
				text.svc_d_logs = tostring(res.logs or "")
				fact.svc_d_state_code = svc_state_code(active_s)
				fact.svc_d_enabled = res.enabled == true
				fact.svc_d_can_toggle = res.can_toggle == true
				fact.svc_d_has_fragment = res.has_fragment == true
				return
			elseif ok and type(res) == "table" then
				text.svc_d_desc = tostring(res.detail or "Failed to load unit details")
				text.svc_d_code = "# " .. tostring(res.detail or "Unavailable")
				text.svc_d_logs = tostring(res.detail or "Unavailable")
				return
			end
		end
		text.svc_d_desc = "Could not inspect unit"
		text.svc_d_code = "# Failed to inspect unit"
		text.svc_d_logs = "Failed to inspect unit"
	end)
end

local function update_cached_unit_state(unit_name: string, active_s: string, sub_s: string, file_s: string, enabled: boolean?, can_toggle: boolean?)
	for _, u in svc_all_units do
		if u.name == unit_name then
			if active_s ~= "" then u.active_state = active_s end
			if sub_s ~= "" then u.sub_state = sub_s end
			if file_s ~= "" then u.file_state = file_s end
			if enabled ~= nil then u.enabled = enabled end
			if can_toggle ~= nil then u.can_toggle = can_toggle end
			break
		end
	end
end

local function run_service_action(scope: string, action: string, unit: string, from_inspector: boolean)
	if from_inspector then
		fact.svc_d_busy = true
	end
	if scope == "system" then
		show_hud("Authenticating: systemctl " .. action .. " " .. unit .. "…")
	end
	run("python3", { BACKEND, "service-action", scope, action, unit }, function(out, code)
		if from_inspector then
			fact.svc_d_busy = false
		end
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				local active_s = tostring(res.active_state or "")
				local sub_s = tostring(res.sub_state or "")
				local file_s = tostring(res.file_state or "")
				update_cached_unit_state(unit, active_s, sub_s, file_s, res.enabled == true, res.can_toggle == true)
				apply_services_filter(false)
				if from_inspector and fact.svc_detail_open and svc_detail_unit == unit then
					load_service_detail(scope, unit, false)
				end
				local past: { [string]: string } = {
					start = "Started",
					stop = "Stopped",
					restart = "Restarted",
					enable = "Enabled",
					disable = "Disabled",
				}
				show_hud((past[action] or "Updated") .. " " .. unit)
				return
			elseif ok and type(res) == "table" then
				show_hud(tostring(res.detail or ("Failed to " .. action .. " " .. unit)))
				return
			end
		end
		show_hud("Failed to " .. action .. " " .. unit)
	end)
end

---------------------------------------------------------------------------
-- Event Handlers
---------------------------------------------------------------------------

-- The Keybindings page (settings_keybindings.luau).
local keyboard = require("settings_keybindings")({
	arg = arg,
	trim = trim,
	show_hud = show_hud,
	backend = BACKEND,
})

local function load_section_data(id: number)
	if id == 1 then
		load_wallpapers(nil, wp_browse_dir)
	elseif id == 2 then
		load_outputs()
	elseif id == 3 then
		load_apps()
	elseif id == 4 then
		load_location()
	elseif id == 5 then
		load_power()
	elseif id == 6 then
		load_about()
	elseif id == 7 then
		load_services(svc_scope, false)
	elseif id == 14 then
		keyboard.load()
	elseif id == 16 then
		load_control_bar()
	end
end

on("open_section", function(p)
	local id = tonumber(arg(p, "id", 1))
	if id == nil then
		return
	end
	open_section_by_id(id)
	load_section_data(id)
end)

on("view_sized", function(p)
	local nw = tonumber(arg(p, "w", 1))
	if nw and nw > 0 and nw ~= win_w then
		win_w = nw
		if fact.page == "display" and #disp_drafts > 0 then
			publish_display_ui()
		end
	end
end)

on("wp_pick_folder", function()
	local picked = sys.ask("files.pick", "folder")
	if type(picked) == "string" and picked ~= "" then
		wp_browse_dir = picked
		load_wallpapers(picked, picked)
		show_hud("Wallpaper folder updated")
	end
end)

on("wp_reload", function()
	load_wallpapers(nil, wp_browse_dir)
	show_hud("Wallpapers reloaded")
end)

on("wp_go_up", function()
	if fact.wp_can_up and wp_parent_dir ~= "" then
		load_wallpapers(nil, wp_parent_dir)
	end
end)

on("wp_select_output", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	if i == 0 then
		wp_target_out = "ALL"
	else
		local name = wp_output_list[i]
		if name then
			wp_target_out = name
		end
	end
	publish_wallpaper_ui()
end)

on("wp_pick_item", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local item = wp_gallery[i + 1]
	if not item then return end
	if item.kind == "dir" then
		load_wallpapers(nil, item.path)
	else
		apply_wallpaper(item.path)
	end
end)

on("wp_random", function()
	local imgs: { WpItem } = {}
	for _, it in wp_gallery do
		if it.kind == "image" then
			table.insert(imgs, it)
		end
	end
	if #imgs == 0 then
		show_hud("Open a subfolder with images first")
		return
	end
	local cur = current_wp_path()
	local idx = math.random(1, #imgs)
	if #imgs > 1 and imgs[idx].path == cur then
		idx = (idx % #imgs) + 1
	end
	apply_wallpaper(imgs[idx].path)
end)

on("disp_reload", function()
	load_outputs()
	show_hud("Displays reloaded")
end)

on("disp_auto_align", function()
	if #disp_drafts == 0 then return end
	local ordered: { DispDraft } = {}
	for _, d in disp_drafts do
		if d.is_primary then table.insert(ordered, d) end
	end
	for _, d in disp_drafts do
		if not d.is_primary then table.insert(ordered, d) end
	end
	local cursor_x = 0
	for _, d in ordered do
		d.x = cursor_x
		d.y = 0
		local lw, _ = logical_size(d)
		cursor_x += lw
	end
	publish_display_ui()
end)

on("disp_drag_start", function(p)
	local i = tonumber(arg(p, "i", 1))
	local px = tonumber(arg(p, "px", 2)) or 0
	local py = tonumber(arg(p, "py", 3)) or 0
	if i == nil then return end
	local idx = i + 1
	local d = disp_drafts[idx]
	if not d then return end
	disp_sel_idx = idx
	disp_drag_state = { idx = idx, start_px = px, start_py = py, start_x = d.x, start_y = d.y }
	fact.disp_dragging = true
	publish_display_ui()
end)

on("disp_drag_move", function(p)
	local ds = disp_drag_state
	if not ds then return end
	local px = tonumber(arg(p, "px", 2)) or ds.start_px
	local py = tonumber(arg(p, "py", 3)) or ds.start_py
	local d = disp_drafts[ds.idx]
	if not d then return end
	local dx = (px - ds.start_px) / math.max(disp_canvas_scale, 0.01)
	local dy = (py - ds.start_py) / math.max(disp_canvas_scale, 0.01)
	local nx, ny = snap_output_pos(ds.idx, ds.start_x + dx, ds.start_y + dy)
	if nx ~= d.x or ny ~= d.y then
		d.x = nx
		d.y = ny
		publish_display_ui()
	end
end)

on("disp_drag_end", function()
	disp_drag_state = nil
	fact.disp_dragging = false
end)

on("disp_set_primary", function()
	local sel = disp_drafts[disp_sel_idx]
	if not sel then return end
	local shift_x = sel.x
	local shift_y = sel.y
	for i, d in disp_drafts do
		d.is_primary = (i == disp_sel_idx)
		d.x -= shift_x
		d.y -= shift_y
	end
	publish_display_ui()
end)

on("disp_pick_rate", function(p)
	local i = tonumber(arg(p, "i", 1))
	local sel = disp_drafts[disp_sel_idx]
	if i == nil or not sel then return end
	local hz = disp_rates_list[i + 1]
	if hz then
		sel.refresh_rate = hz
		publish_display_ui()
	end
end)

on("disp_pick_orient", function(p)
	local i = tonumber(arg(p, "i", 1))
	local sel = disp_drafts[disp_sel_idx]
	if i == nil or not sel then return end
	local ori = DISP_ORIENTS[i + 1]
	if ori then
		sel.transform = ori.value
		publish_display_ui()
	end
end)

on("disp_pick_scale", function(p)
	local i = tonumber(arg(p, "i", 1))
	local sel = disp_drafts[disp_sel_idx]
	if i == nil or not sel then return end
	local sc = DISP_SCALES[i + 1]
	if sc then
		sel.scale = sc
		publish_display_ui()
	end
end)

on("disp_reset", function()
	disp_drafts = {}
	for _, o in disp_orig do
		table.insert(disp_drafts, clone_draft(o))
	end
	fact.disp_needs_include = false
	publish_display_ui()
	show_hud("Display changes discarded")
end)

on("disp_apply", function()
	if #disp_drafts == 0 then return end
	local list = {}
	for i, d in disp_drafts do
		local o = disp_orig[i]
		local entry: { [string]: any } = {
			name = d.name,
			x = d.x,
			y = d.y,
			scale = d.scale,
			transform = d.transform,
			is_primary = d.is_primary,
		}
		-- Only send Mode when the user changed resolution/refresh rate (avoids
		-- unnecessary mode-set flicker on position-only rearrangements).
		local mode_changed = (not o) or (d.width ~= o.width) or (d.height ~= o.height)
			or (math.abs(d.refresh_rate - o.refresh_rate) > 0.05)
		if mode_changed and #d.modes > 0 then
			entry.width = d.width
			entry.height = d.height
			entry.refresh_rate = d.refresh_rate
		end
		table.insert(list, entry)
	end
	local payload = json.encode({ outputs = list })
	run("python3", { BACKEND, "outputs-apply" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				local r = res.result
				if type(r) == "table" and r.included == false and type(r.config_file) == "string" and r.config_file ~= "" then
					fact.disp_needs_include = true
					text.disp_status_text = 'Tip: include "' .. basename(r.config_file) .. '" in your compositor config'
				else
					fact.disp_needs_include = false
					text.disp_status_text = "Display layout applied and persisted"
				end
				disp_orig = {}
				for _, d in disp_drafts do
					table.insert(disp_orig, clone_draft(d))
				end
				fact.disp_dirty = false
				show_hud("Display configuration applied")
				after(350, load_outputs)
				return
			elseif ok and type(res) == "table" and type(res.detail) == "string" then
				text.disp_status_text = res.detail
				show_hud(res.detail)
				return
			end
		end
		show_hud("Could not apply display settings")
	end, { input = payload })
end)

on("go_home", function()
	fact.svc_detail_open = false
	fact.page = "home"
	text.header_title = "Settings"
	publish_tiles()
end)

on("search_submit", function()
	if fact.page == "home" and #visible_tile_ids == 1 then
		local id = visible_tile_ids[1]
		open_section_by_id(id)
		load_section_data(id)
	end
end)

on("apps_reload", function()
	load_apps()
	show_hud("Rescanned installed applications")
end)

on("loc_set_clock", function(p)
	local mode = tonumber(arg(p, "mode", 1)) or 0
	loc_clock_24h = (mode == 1)
	publish_location_ui()
	apply_location({ clock_24h = loc_clock_24h }, if loc_clock_24h then "24-hour clock enabled" else "12-hour clock enabled")
end)

on("loc_save_weather", function()
	loc_weather_city = trim(text.weather_input or "")
	apply_location({ weather_city = loc_weather_city }, if loc_weather_city ~= "" then ("Weather set to " .. loc_weather_city) else "Weather location cleared")
end)

on("pwr_reload", function()
	load_power()
	show_hud("Power status refreshed")
end)

on("pwr_set_profile", function(p)
	local idx = tonumber(arg(p, "idx", 1))
	if idx == nil then return end
	local target = PWR_PROFILES[idx + 1]
	if not target then return end
	pwr_profile = target
	publish_power_ui()
	run("python3", { BACKEND, "power-set-profile", target }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				text.pwr_ppd_status = "Active profile: " .. target .. " (via powerprofilesctl)"
				show_hud("Power profile: " .. (PWR_PROFILE_LABELS[idx + 1] or target))
				return
			elseif ok and type(res) == "table" and type(res.detail) == "string" then
				text.pwr_ppd_status = res.detail
				show_hud(res.detail)
				return
			end
		end
		show_hud("Could not change power profile")
	end)
end)

on("pwr_pick_lock", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local c = PWR_LOCK_CHOICES[i + 1]
	if c then
		pwr_lock_min = c.min
		apply_power_idle()
	end
end)

on("pwr_pick_screen", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local c = PWR_SCREEN_CHOICES[i + 1]
	if c then
		pwr_screen_min = c.min
		apply_power_idle()
	end
end)

on("pwr_pick_suspend", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local c = PWR_SUSPEND_CHOICES[i + 1]
	if c then
		pwr_suspend_min = c.min
		apply_power_idle()
	end
end)

on("pwr_pick_hibernate", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local c = PWR_HIB_CHOICES[i + 1]
	if c then
		pwr_hibernate_min = c.min
		apply_power_idle()
	end
end)

on("pwr_pick_lid", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then return end
	local c = PWR_LID_CHOICES[i + 1]
	if c then
		pwr_lid_action = c.val
		apply_power_idle()
	end
end)

on("set_widget_style", function(p)
	local mode = tonumber(arg(p, "mode", 1)) or 0
	state.widget_style = if mode == 1 then "solid" else "liquid"
	schedule_apply(true)
end)

on("set_color_scheme", function(p)
	local mode = tonumber(arg(p, "mode", 1)) or 0
	state.color_scheme = if mode == 1 then "light" else "dark"
	if state.dynamic_color then
		sync_appearance_ui()
		run_dynamic_colors()
	else
		schedule_apply(true)
	end
end)

on("toggle_dynamic_color", function()
	state.dynamic_color = not state.dynamic_color
	if state.dynamic_color then
		sync_appearance_ui()
		run_dynamic_colors()
	else
		text.dynamic_status = "Extract accent & tint from active wallpaper via matugen"
		schedule_apply(true)
	end
end)

on("refresh_dynamic_color", function()
	if state.dynamic_color then
		run_dynamic_colors()
	end
end)

on("pick_accent", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then
		return
	end
	local preset = ACCENT_PRESETS[i + 1]
	if not preset then
		return
	end
	state.dynamic_color = false
	state.accent_color = preset.hex
	state.use_custom_accent = true
	text.dynamic_status = "Extract accent & tint from active wallpaper via matugen"
	schedule_apply(true)
end)

on("pick_tint", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then
		return
	end
	if i == 0 then
		state.use_custom_tint = false
		schedule_apply(true)
		return
	end
	local preset = TINT_PRESETS[i]
	if not preset then
		return
	end
	state.tint_color = preset.hex
	state.use_custom_tint = true
	schedule_apply(true)
end)

on("set_tint_intensity", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.27, 0, 1)
	local next_ti = round(v * 90)
	if next_ti ~= state.tint_intensity then
		state.tint_intensity = next_ti
		schedule_apply(false)
	end
end)

on("reset_tint", function()
	state.use_custom_tint = false
	state.tint_color = if state.color_scheme == "light" then "#edf1f8" else "#14171c"
	schedule_apply(true)
end)

on("set_font_size", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.25, 0, 1)
	local next_sz = round(8 + v * 12)
	if next_sz ~= state.font_size then
		state.font_size = next_sz
		schedule_apply(false)
	end
end)

on("set_cursor_size", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.1667, 0, 1)
	local next_sz = 16 + round(v * 24) * 2
	if next_sz ~= state.cursor_size then
		state.cursor_size = next_sz
		schedule_apply(false)
	end
end)

on("set_corner_size", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.78, 0, 1)
	local next_c = round(v * 28)
	if next_c ~= state.corner_size then
		state.corner_size = next_c
		schedule_apply(false)
	end
end)

on("set_widget_corner_size", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.78, 0, 1)
	local next_wc = round(v * 28)
	if next_wc ~= state.widget_corner_size then
		state.widget_corner_size = next_wc
		schedule_apply(false)
	end
end)

-- Control Bar events
on("cb_toggle_pinned", function()
	cb_state.pinned = not cb_state.pinned
	schedule_apply_control_bar(true)
	show_hud(if cb_state.pinned then "Control Bar pinned" else "Control Bar unpinned (auto-hide)")
end)

on("cb_toggle_intelligent", function()
	cb_state.intelligent_autohide = not cb_state.intelligent_autohide
	schedule_apply_control_bar(true)
	show_hud(if cb_state.intelligent_autohide then "Intelligent auto-hide enabled" else "Intelligent auto-hide disabled")
end)

on("cb_set_edge", function(p)
	local idx = tonumber(arg(p, "idx", 1)) or 0
	local next_edge = if idx >= 1 then "top" else "bottom"
	if next_edge ~= cb_state.edge then
		cb_state.edge = next_edge
		schedule_apply_control_bar(true)
		show_hud(if next_edge == "top" then "Control Bar moved to Top" else "Control Bar moved to Bottom")
	end
end)

on("cb_pick_align", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then
		return
	end
	local opt = CB_ALIGN_CHOICES[round(i) + 1]
	if opt and opt.key ~= cb_state.align then
		cb_state.align = opt.key
		schedule_apply_control_bar(true)
	end
end)

on("cb_pick_width_mode", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then
		return
	end
	local opt = CB_WIDTH_CHOICES[round(i) + 1]
	if opt and opt.key ~= cb_state.width_mode then
		cb_state.width_mode = opt.key
		schedule_apply_control_bar(true)
	end
end)

on("cb_set_width_pct", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.5556, 0, 1)
	local next_pct = clamp(round(10 + v * 90), 10, 100)
	if next_pct ~= cb_state.width_pct then
		cb_state.width_pct = next_pct
		schedule_apply_control_bar(false)
	end
end)

on("cb_set_width_px", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.1636, 0, 1)
	local next_px = clamp(round((360 + v * 2200) / 10) * 10, 360, 2560)
	if next_px ~= cb_state.width_px then
		cb_state.width_px = next_px
		schedule_apply_control_bar(false)
	end
end)

on("cb_set_edge_gap", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.4375, 0, 1)
	local next_eg = clamp(round(v * 32), 0, 32)
	if next_eg ~= cb_state.edge_gap then
		cb_state.edge_gap = next_eg
		schedule_apply_control_bar(false)
	end
end)

on("cb_set_window_gap", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.125, 0, 1)
	local next_wg = clamp(round(v * 32), 0, 32)
	if next_wg ~= cb_state.window_gap then
		cb_state.window_gap = next_wg
		schedule_apply_control_bar(false)
	end
end)

on("set_gaps", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.31, 0, 1)
	local next_g = round(v * 32)
	if next_g ~= state.gaps then
		state.gaps = next_g
		schedule_apply(false)
	end
end)

on("set_border_size", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.33, 0, 1)
	local next_b = round(v * 6)
	if next_b ~= state.border_size then
		state.border_size = next_b
		schedule_apply(false)
	end
end)

on("toggle_blur_enabled", function()
	state.blur_enabled = not state.blur_enabled
	schedule_apply(true)
end)

on("set_blur_intensity", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.5, 0, 1)
	local next_i = round(v * 100)
	if next_i ~= state.blur_intensity then
		state.blur_intensity = next_i
		if next_i > 0 then
			state.blur_passes = clamp(1 + round((next_i / 100) * 4), 1, 6)
			state.blur_offset = clamp(round((0.5 + (next_i / 100) * 5.0) * 2) / 2, 0.5, 10.0)
		end
		schedule_apply(false)
	end
end)

on("set_blur_noise", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.08, 0, 1)
	local next_n = round(v * 100)
	if next_n ~= state.blur_noise then
		state.blur_noise = next_n
		schedule_apply(false)
	end
end)

on("set_blur_frost", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.3, 0, 1)
	local next_f = round(v * 100)
	if next_f ~= state.blur_frost then
		state.blur_frost = next_f
		schedule_apply(false)
	end
end)

on("set_refraction_intensity", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.5, 0, 1)
	local next_r = round(v * 100)
	if next_r ~= state.refraction_intensity then
		state.refraction_intensity = next_r
		schedule_apply(false)
	end
end)

on("toggle_blur_advanced", function()
	state.blur_advanced = not state.blur_advanced
	schedule_apply(true)
end)

on("set_blur_passes", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.4, 0, 1)
	local next_p = clamp(1 + round(v * 5), 1, 6)
	if next_p ~= state.blur_passes then
		state.blur_passes = next_p
		schedule_apply(false)
	end
end)

on("set_blur_offset", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.2632, 0, 1)
	local next_o = clamp(round((0.5 + v * 9.5) * 2) / 2, 0.5, 10.0)
	if math.abs(next_o - state.blur_offset) > 0.001 then
		state.blur_offset = next_o
		schedule_apply(false)
	end
end)

on("set_blur_saturation", function(p)
	local v = clamp(tonumber(arg(p, "v", 1)) or 0.6, 0, 1)
	local next_s = clamp(round((v * 200) / 5) * 5, 0, 200)
	if next_s ~= state.blur_saturation then
		state.blur_saturation = next_s
		schedule_apply(false)
	end
end)

on("open_picker", function(p)
	local kind = tonumber(arg(p, "kind", 1))
	if kind == nil then
		return
	end
	picker_kind = kind
	text.picker_query = ""
	if kind == 0 then
		text.picker_title = "Font Family"
	elseif kind == 1 then
		text.picker_title = "Cursor Theme"
	elseif kind == 2 then
		text.picker_title = "Icon Theme"
	elseif kind == 3 then
		text.picker_title = "Display Resolution"
	elseif kind == 4 then
		text.picker_title = "Default Web Browser"
	elseif kind == 5 then
		text.picker_title = "Default File Manager"
	elseif kind == 6 then
		text.picker_title = "Default Terminal"
	elseif kind == 7 then
		text.picker_title = "Default Text Editor"
	elseif kind == 8 then
		text.picker_title = "Default Image Viewer"
	elseif kind == 9 then
		text.picker_title = "Default Video Player"
	elseif kind == 10 then
		text.picker_title = "System Timezone"
	end
	publish_picker_list()
	fact.picker_open = true
end)

on("close_picker", function()
	fact.picker_open = false
	picker_kind = -1
end)

on("pick_option", function(p)
	local i = tonumber(arg(p, "i", 1))
	if i == nil then
		return
	end
	local choice = picker_filtered[i + 1]
	local choice_val = picker_filtered_vals[i + 1] or choice
	if not choice then
		return
	end
	local app_cat = APP_CAT_FOR_PICKER[picker_kind]
	if app_cat then
		fact.picker_open = false
		picker_kind = -1
		set_default_app(app_cat, choice_val, choice)
		return
	end
	if picker_kind == 10 then
		fact.picker_open = false
		picker_kind = -1
		loc_timezone = choice_val
		publish_location_ui()
		apply_location({ timezone = choice_val }, "Timezone set to " .. choice_val)
		return
	end
	if picker_kind == 3 then
		local sel = disp_drafts[disp_sel_idx]
		if sel then
			local ws, hs = string.match(choice, "^(%d+)x(%d+)$")
			local nw, nh = tonumber(ws), tonumber(hs)
			if nw and nh then
				sel.width = nw
				sel.height = nh
				local best_hz = 0
				for _, m in sel.modes do
					if m.width == nw and m.height == nh and m.refresh_rate > best_hz then
						best_hz = m.refresh_rate
					end
				end
				if best_hz > 0 then
					sel.refresh_rate = best_hz
				end
				publish_display_ui()
			end
		end
		fact.picker_open = false
		picker_kind = -1
		return
	end
	if picker_kind == 0 then
		state.font_family = choice
	elseif picker_kind == 1 then
		state.cursor_theme = choice
	elseif picker_kind == 2 then
		state.icon_theme = choice
	end
	fact.picker_open = false
	picker_kind = -1
	schedule_apply(true)
	show_hud("Applied " .. choice)
end)

on("refresh_about", function()
	load_about()
	show_hud("System info refreshed")
end)

on("check_updates", check_updates_async)

-- Services (systemd) event handlers
on("fact:svc_list.first", function(first)
	local f = tonumber(first) or 0
	publish_services_slice(f)
end)

on("svc_reload", function()
	load_services(svc_scope, true)
end)

on("svc_set_scope", function(p)
	local sc_id = tonumber(arg(p, "scope", 1))
	local next_scope = if sc_id == 1 then "system" else "user"
	if next_scope ~= svc_scope or not svc_loaded_once then
		load_services(next_scope, false)
	end
end)

on("svc_set_type", function(p)
	local k = tonumber(arg(p, "kind", 1))
	if k == nil then return end
	svc_type_filter = clamp(round(k), 0, 5)
	fact.svc_type_filter = svc_type_filter
	apply_services_filter(true)
end)

on("svc_set_state", function(p)
	local k = tonumber(arg(p, "kind", 1))
	if k == nil then return end
	svc_state_filter = clamp(round(k), 0, 4)
	fact.svc_state_filter = svc_state_filter
	apply_services_filter(true)
end)

on("svc_clear_search", function()
	text.svc_query = ""
	fact.svc_has_query = false
	apply_services_filter(true)
end)

on("svc_toggle_enable", function(p)
	local idx = tonumber(arg(p, "i", 1))
	if idx == nil then return end
	local u = svc_filtered[idx + 1]
	if not u or not u.can_toggle then return end
	local act = if u.enabled then "disable" else "enable"
	run_service_action(svc_scope, act, u.name, false)
end)

on("svc_open_detail", function(p)
	local idx = tonumber(arg(p, "i", 1))
	if idx == nil then return end
	local u = svc_filtered[idx + 1]
	if not u then return end
	text.svc_d_desc = u.description
	text.svc_d_file_state = u.file_state
	text.svc_d_active_text = u.active_state
	fact.svc_d_state_code = svc_state_code(u.active_state)
	fact.svc_d_enabled = u.enabled
	fact.svc_d_can_toggle = u.can_toggle
	fact.svc_d_busy = false
	load_service_detail(svc_scope, u.name, true)
end)

on("svc_close_detail", function()
	fact.svc_detail_open = false
	fact.svc_d_busy = false
end)

on("svc_set_tab", function(p)
	local t = tonumber(arg(p, "tab", 1))
	if t == nil then return end
	fact.svc_d_tab = clamp(round(t), 0, 2)
end)

on("svc_refresh_detail", function()
	if svc_detail_unit ~= "" then
		load_service_detail(svc_detail_scope, svc_detail_unit, false)
		show_hud("Refreshed " .. svc_detail_unit)
	end
end)

on("svc_action", function(p)
	local act_id = tonumber(arg(p, "act", 1))
	if act_id == nil or svc_detail_unit == "" or fact.svc_d_busy then return end
	local act_name = SVC_ACTION_MAP[round(act_id)]
	if not act_name then return end
	run_service_action(svc_detail_scope, act_name, svc_detail_unit, true)
end)

on("svc_open_file", function()
	if svc_detail_unit == "" then return end
	run("python3", { BACKEND, "service-open", svc_detail_scope, "open", svc_detail_unit }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				show_hud("Opened unit file in editor")
				return
			elseif ok and type(res) == "table" then
				show_hud(tostring(res.detail or "Could not open unit file"))
				return
			end
		end
		show_hud("Could not open unit file")
	end)
end)

on("svc_edit_override", function()
	if svc_detail_unit == "" then return end
	run("python3", { BACKEND, "service-open", svc_detail_scope, "edit", svc_detail_unit }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				show_hud("Opened systemctl edit in terminal")
				return
			elseif ok and type(res) == "table" then
				show_hud(tostring(res.detail or "Could not launch terminal editor"))
				return
			end
		end
		show_hud("Could not launch terminal editor")
	end)
end)

-- Live-filter Home tiles, Picker modal, and Services list as the user types.
local last_search_q = ""
local last_picker_q = ""
local last_svc_q = ""
every(120, function()
	local sq = text.search_q or ""
	if sq ~= last_search_q then
		last_search_q = sq
		if fact.page == "home" then
			publish_tiles()
		end
	end
	if fact.picker_open then
		local pq = text.picker_query or ""
		if pq ~= last_picker_q then
			last_picker_q = pq
			publish_picker_list()
		end
	else
		last_picker_q = ""
	end
	if fact.page == "services" and not fact.svc_detail_open then
		local vq = text.svc_query or ""
		if vq ~= last_svc_q then
			last_svc_q = vq
			apply_services_filter(true)
		end
	end
end)

-- Refresh live About stats (uptime, RAM) periodically while viewing About.
every(15000, function()
	if fact.page == "about" then
		load_about()
	end
end)

---------------------------------------------------------------------------
-- Startup Hydration
---------------------------------------------------------------------------

local function apply_loaded_settings(s: any)
	if type(s) ~= "table" then
		return
	end
	if type(s.appearance) == "table" then
		local a = s.appearance
		if a.widget_style == "solid" or a.widget_style == "liquid" then
			state.widget_style = a.widget_style
		end
		if a.color_scheme == "light" or a.color_scheme == "dark" then
			state.color_scheme = a.color_scheme
		end
		if type(a.accent_color) == "string" and a.accent_color ~= "" then
			state.accent_color = a.accent_color
		end
		if type(a.tint_color) == "string" and a.tint_color ~= "" then
			state.tint_color = a.tint_color
		end
		if type(a.tint_intensity) == "number" then
			state.tint_intensity = clamp(round(a.tint_intensity), 0, 90)
		end
		if type(a.use_custom_accent) == "boolean" then
			state.use_custom_accent = a.use_custom_accent
		end
		if type(a.use_custom_tint) == "boolean" then
			state.use_custom_tint = a.use_custom_tint
		end
		if type(a.dynamic_color) == "boolean" then
			state.dynamic_color = a.dynamic_color
		end
		if type(a.font_family) == "string" and a.font_family ~= "" then
			state.font_family = a.font_family
		end
		if type(a.font_size) == "number" then
			state.font_size = clamp(round(a.font_size), 8, 20)
		end
		if type(a.cursor_theme) == "string" then
			state.cursor_theme = a.cursor_theme
		end
		if type(a.cursor_size) == "number" then
			state.cursor_size = clamp(round(a.cursor_size), 16, 64)
		end
		if type(a.icon_theme) == "string" then
			state.icon_theme = a.icon_theme
		end
		if type(a.corner_size) == "number" then
			state.corner_size = clamp(round(a.corner_size), 0, 28)
		end
		if type(a.widget_corner_size) == "number" then
			state.widget_corner_size = clamp(round(a.widget_corner_size), 0, 28)
		elseif type(a.corner_size) == "number" then
			state.widget_corner_size = state.corner_size
		end
		if type(a.gaps) == "number" then
			state.gaps = clamp(round(a.gaps), 0, 32)
		end
		if type(a.border_size) == "number" then
			state.border_size = clamp(round(a.border_size), 0, 6)
		end
		if type(a.blur_enabled) == "boolean" then
			state.blur_enabled = a.blur_enabled
		end
		if type(a.blur_intensity) == "number" then
			state.blur_intensity = clamp(round(a.blur_intensity), 0, 100)
		end
		if type(a.blur_noise) == "number" then
			state.blur_noise = clamp(round(a.blur_noise), 0, 100)
		end
		if type(a.blur_frost) == "number" then
			state.blur_frost = clamp(round(a.blur_frost), 0, 100)
		end
		if type(a.refraction_intensity) == "number" then
			state.refraction_intensity = clamp(round(a.refraction_intensity), 0, 100)
		end
		if type(a.blur_advanced) == "boolean" then
			state.blur_advanced = a.blur_advanced
		end
		if type(a.blur_passes) == "number" then
			state.blur_passes = clamp(round(a.blur_passes), 1, 6)
		end
		if type(a.blur_offset) == "number" then
			state.blur_offset = clamp(round(a.blur_offset * 2) / 2, 0.5, 10.0)
		end
		if type(a.blur_saturation) == "number" then
			state.blur_saturation = clamp(round(a.blur_saturation / 5) * 5, 0, 200)
		end
	end
	if type(s.location) == "table" then
		local l = s.location
		if type(l.timezone) == "string" and l.timezone ~= "" then
			loc_timezone = l.timezone
		end
		if type(l.clock_24h) == "boolean" then
			loc_clock_24h = l.clock_24h
		end
		if type(l.weather_city) == "string" then
			loc_weather_city = l.weather_city
			text.weather_input = l.weather_city
		end
	end
	if type(s.power) == "table" then
		local pw = s.power
		if type(pw.profile) == "string" and pw.profile ~= "" then
			pwr_profile = pw.profile
		end
		if type(pw.lock_min) == "number" then pwr_lock_min = pw.lock_min end
		if type(pw.screen_off_min) == "number" then pwr_screen_min = pw.screen_off_min end
		if type(pw.suspend_min) == "number" then pwr_suspend_min = pw.suspend_min end
		if type(pw.hibernate_min) == "number" then pwr_hibernate_min = pw.hibernate_min end
		if type(pw.lid_action) == "string" and pw.lid_action ~= "" then pwr_lid_action = pw.lid_action end
	end
	if type(s.control_bar) == "table" then
		apply_control_bar_data(s.control_bar)
	end
end

-- Synchronously hydrate from Pleamar's local cache before the first frame so
-- border radii, glass appearance, and tile subtitles never flash on open.
local ok_cache, cached = pcall(sys.ask, "files.read", STARTUP_CACHE, "json")
local hydrated_from_cache = false
if ok_cache and type(cached) == "table" then
	apply_loaded_settings(cached)
	if type(cached.summaries) == "table" then
		if type(cached.summaries.wp) == "string" and cached.summaries.wp ~= "" then
			wp_summary = cached.summaries.wp
		end
		if type(cached.summaries.disp) == "string" and cached.summaries.disp ~= "" then
			disp_summary = cached.summaries.disp
		end
		if type(cached.summaries.about) == "string" and cached.summaries.about ~= "" then
			about_summary = cached.summaries.about
		end
	end
	hydrated_from_cache = true
end

if hydrated_from_cache then
	publish_location_ui()
	publish_power_ui()
	publish_control_bar_ui()
	sync_appearance_ui()
	startup_cache_ready = true
	fact.scene_shown = false
	fact.ui_ready = true
elseif ok_cache then
	-- Cold start (no cache yet): wait briefly for fast `load-settings` before
	-- revealing the window so default border radius and colors never flash.
	fact.scene_shown = false
	fact.ui_ready = false
	after(400, function()
		if not fact.ui_ready then
			publish_location_ui()
			publish_power_ui()
			publish_control_bar_ui()
			sync_appearance_ui()
			startup_cache_ready = true
			fact.ui_ready = true
		end
	end)
else
	-- Running without permissions (e.g. `pleamar --layout`): render defaults.
	publish_control_bar_ui()
	sync_appearance_ui()
end

if ok_cache then
	on("shown", function()
		fact.scene_shown = true
	end)
	after(350, function()
		fact.scene_shown = true
	end)

	run("python3", { BACKEND, "load-settings" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				apply_loaded_settings(res.settings)
			end
		end
		startup_cache_ready = true
		publish_location_ui()
		publish_power_ui()
		publish_control_bar_ui()
		sync_appearance_ui()
		save_startup_cache()
		fact.ui_ready = true
	end)

	run("python3", { BACKEND, "load-themes" }, function(out, code)
		if code == 0 and out and out ~= "" then
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				if type(res.fonts) == "table" then
					installed_fonts = res.fonts
				end
				if type(res.cursors) == "table" then
					installed_cursors = res.cursors
				end
				if type(res.icons) == "table" then
					installed_icons = res.icons
				end
				if fact.picker_open then
					publish_picker_list()
				end
			end
		end
	end)

	load_about()
	load_outputs()
	load_wallpapers(nil)
end
