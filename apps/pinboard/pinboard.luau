--!strict
-- Pinboard's logic: infinite canvas camera, clipboard & drag-and-drop image
-- import, selection/z-order/dragging/deletion, and session/.pin persistence.

local HELPER = "scripts/board.py"
local sessions = require("sessions")(HELPER)
local VIDEO_FEEDER = "scripts/video_feed.py"
local NEW_WINDOW_SCRIPT = "scripts/new-window.sh"
local MAX_ITEMS = 128
local MAX_HISTORY = 64
local MIN_ZOOM = 0.05
local MAX_ZOOM = 16.0
local SAVE_DEBOUNCE_MS = 350
local HUD_MS = 1400
local CASCADE_WORLD = 28
local MENU_W = 196
local MENU_H = 123
local MENU_MARGIN = 10
local VIDEO_MAX_H = 1080
local VIDEO_SKIP_S = 5.0
local SCRUB_THROTTLE_S = 0.07
local SPEED_STEPS = { 1.0, 0.5, 0.25, 1.25, 1.5, 1.75, 2.0 }
local FILM_CARD_W = 92
local FILM_GAP = 6
local FILM_STEP = FILM_CARD_W + FILM_GAP
local FILM_MAX_SLOTS = 32
local THUMB_CHUNK = 32
-- At most this many filmstrip thumbnails are kept (film_cache.luau); at
-- 160 px wide, a few MB in $XDG_RUNTIME_DIR.
local THUMB_CACHE_MAX = 1024
local FILM_DRAG_DEBOUNCE_MS = 90
local LOAD_SPIN_PERIOD_S = 0.9
local IMPORT_PILL_DELAY_MS = 120

type BoardItem = {
	id: string,
	file: string, -- relative path inside board folder: "images/<id>.<ext>"
	abs: string, -- resolved absolute path for Pleamar's image loader / ffmpeg
	name: string,
	x: number,
	y: number,
	w: number,
	h: number,
	is_video: boolean?,
	duration: number?,
	fps: number?,
	speed: number?,
	playing: boolean?,
	pos: number?,
	started_at: number?,
	stream_name: string?,
	pending_stream: string?,
	stream_seq: number?,
	stream_ready: boolean?,
}

type ScrubState = {
	item_id: string,
	was_playing: boolean,
	moved: boolean,
	last_seek_at: number,
}

type DragItemOrigin = {
	id: string,
	start_x: number,
	start_y: number,
}

type ItemSnapshot = {
	id: string,
	file: string,
	abs: string,
	name: string,
	x: number,
	y: number,
	w: number,
	h: number,
	is_video: boolean?,
	duration: number?,
	fps: number?,
	speed: number?,
	playing: boolean?,
	pos: number?,
}

type HistorySnapshot = {
	label: string,
	items: { ItemSnapshot },
	selected_ids: { [string]: boolean },
}

type FilmDragState = {
	item_id: string,
	frame: number,
	start_px: number,
	start_py: number,
	dragging: boolean,
}

type DragState = {
	mode: "pan" | "item" | "zooming" | "marquee",
	start_px: number,
	start_py: number,
	start_pan_x: number,
	start_pan_y: number,
	start_zoom: number,
	drag_items: { DragItemOrigin }?,
	collapse_to_id: string?,
	marquee_base: { [string]: boolean }?,
	undo_snap: HistorySnapshot?,
	moved: boolean,
	middle: boolean?,
	seen_down: boolean?,
	started_at: number?,
	released_at: number?,
}

local work_dir = ""
local is_autosave = false
local current_file: string? = nil
local recents = require("recents")(HELPER, function(): string?
	return current_file
end)
local dirty = false
local view_w = 1100
local view_h = 720
local camera = {
	pan_x = 550,
	pan_y = 360,
	zoom = 1.0,
}

type AppearanceMode = "matte" | "liquid" | "clear"

local APPEARANCE_NAMES: { [number]: AppearanceMode } = {
	[0] = "matte",
	[1] = "liquid",
	[2] = "clear",
}

local APPEARANCE_LABELS: { [AppearanceMode]: string } = {
	matte = "Matte",
	liquid = "Liquid glass",
	clear = "Clear",
}

local VALID_APPEARANCE: { [string]: boolean } = {
	matte = true,
	liquid = true,
	clear = true,
}

local items: { BoardItem } = {}
local selected_ids: { [string]: boolean } = {}
local selected_id: string? = nil -- non-nil only when exactly 1 item is selected (drives video HUD)
local undo_stack: { HistorySnapshot } = {}
local redo_stack: { HistorySnapshot } = {}
local canvas_locked = false
local global_appearance: AppearanceMode = "matte"
local global_show_grid = true
local global_canvas_drag: string = "pan"
local global_drag_zoom_mod: string = "alt"
local global_scroll_zoom_mod: string = "none"
local req_fullscreen_seq = 0
local board_appearance_override: AppearanceMode? = nil
local board_grid_override: boolean? = nil

local VALID_CANVAS_DRAG: { [string]: boolean } = { pan = true, select = true }
local VALID_DRAG_ZOOM_MOD: { [string]: boolean } = { alt = true, ctrl = true, shift = true, off = true }
local VALID_SCROLL_ZOOM_MOD: { [string]: boolean } = { none = true, ctrl = true, alt = true, shift = true }
local CANVAS_DRAG_NAMES: { [number]: string } = { [0] = "pan", [1] = "select" }
local DRAG_ZOOM_MOD_NAMES: { [number]: string } = { [0] = "alt", [1] = "ctrl", [2] = "shift", [3] = "off" }
local SCROLL_ZOOM_MOD_NAMES: { [number]: string } = { [0] = "none", [1] = "ctrl", [2] = "alt", [3] = "shift" }

type KbActionDef = {
	id: string,
	section: string,
	label: string,
	defaults: { string },
	hint_text: string?,
}

local KB_ACTIONS: { KbActionDef } = {
	{ id = "file_new", section = "FILE", label = "New", defaults = { "ctrl+n", "" }, hint_text = "sc_new" },
	{ id = "file_open", section = "FILE", label = "Open…", defaults = { "ctrl+o", "" }, hint_text = "sc_open" },
	{ id = "file_save", section = "FILE", label = "Save", defaults = { "ctrl+s", "" }, hint_text = "sc_save" },
	{ id = "file_save_as", section = "FILE", label = "Save as…", defaults = { "ctrl+shift+s", "" }, hint_text = "sc_save_as" },
	{ id = "file_quit", section = "FILE", label = "Quit", defaults = { "ctrl+q", "" } },
	{ id = "edit_copy", section = "EDIT", label = "Copy", defaults = { "ctrl+c", "" }, hint_text = "sc_copy" },
	{ id = "edit_paste", section = "EDIT", label = "Paste", defaults = { "ctrl+v", "shift+insert" }, hint_text = "sc_paste" },
	{ id = "edit_select_all", section = "EDIT", label = "Select all", defaults = { "ctrl+a", "" } },
	{ id = "edit_delete", section = "EDIT", label = "Delete", defaults = { "delete", "backspace" } },
	{ id = "edit_undo", section = "EDIT", label = "Undo", defaults = { "ctrl+z", "" } },
	{ id = "edit_redo", section = "EDIT", label = "Redo", defaults = { "ctrl+shift+z", "ctrl+y" } },
	{ id = "view_reset", section = "VIEW", label = "Reset view", defaults = { "0", "home" } },
	{ id = "view_fit", section = "VIEW", label = "Fit view", defaults = { "f", "" } },
	{ id = "view_fullscreen", section = "VIEW", label = "Fullscreen", defaults = { "f11", "" } },
	{ id = "view_lock", section = "VIEW", label = "Lock canvas", defaults = { "ctrl+l", "" } },
	{ id = "vid_play_pause", section = "VIDEO", label = "Play / pause", defaults = { "k", "" } },
	{ id = "vid_skip_back", section = "VIDEO", label = "Skip back 5s", defaults = { "left", "" } },
	{ id = "vid_skip_fwd", section = "VIDEO", label = "Skip forward 5s", defaults = { "right", "" } },
	{ id = "vid_prev_frame", section = "VIDEO", label = "Previous frame", defaults = { "comma", "" } },
	{ id = "vid_next_frame", section = "VIDEO", label = "Next frame", defaults = { "period", "" } },
	{ id = "align_left", section = "ALIGNMENT", label = "Align left", defaults = { "ctrl+left", "" }, hint_text = "sc_align_left" },
	{ id = "align_right", section = "ALIGNMENT", label = "Align right", defaults = { "ctrl+right", "" }, hint_text = "sc_align_right" },
	{ id = "align_top", section = "ALIGNMENT", label = "Align top", defaults = { "ctrl+up", "" }, hint_text = "sc_align_top" },
	{ id = "align_bottom", section = "ALIGNMENT", label = "Align bottom", defaults = { "ctrl+down", "" }, hint_text = "sc_align_bottom" },
}

local KB_INDEX_BY_ID: { [string]: number } = {}
local keybindings: { { string } } = {}
for i, def in KB_ACTIONS do
	KB_INDEX_BY_ID[def.id] = i
	keybindings[i] = { def.defaults[1], def.defaults[2] }
end
local combo_to_action: { [string]: string } = {}
local kb_capture: { action_idx: number, slot: number }? = nil
local publish_keybindings: () -> ()
local drag: DragState? = nil
local scrub: ScrubState? = nil
local film_drag: FilmDragState? = nil
local id_seq = 0
local board_gen = 0
local board_loaded = false
local file_loading = false
local file_load_gen = 0
local import_inflight = 0
local import_show_token = 0
local import_pill_visible = false
local load_ticker: any = nil
local load_spin_start = 0
local vid_ticker: any = nil
local frames_open = false
local film_item_id: string? = nil
local film_scroll_px = 0
local film_last_active_frame = -1
local film_drag_token = 0
local film_thumbs = require("film_cache")({ feeder = VIDEO_FEEDER, chunk = THUMB_CHUNK, max_frames = THUMB_CACHE_MAX })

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

local function trim(s: string): string
	return (string.match(s, "^%s*(.-)%s*$") or "")
end

local function display_filename(raw_path: string): string
	local s = trim(raw_path)
	s = string.gsub(s, "/+$", "")
	local base = string.match(s, "([^/]+)$") or s
	if string.sub(s, 1, 7) == "file://" then
		base = string.gsub(base, "%%(%x%x)", function(hex)
			local n = tonumber(hex, 16)
			return if n then string.char(n) else ("%" .. hex)
		end)
	end
	return if base ~= "" then base else "board.pin"
end

local function next_id(): string
	id_seq += 1
	return string.format("img-%d-%d", math.floor(os.time()), id_seq)
end

local function format_zoom(z: number): string
	return string.format("%d%%", math.floor(z * 100 + 0.5))
end

local function format_timecode(sec: number): string
	local s = math.max(0, math.floor(sec + 0.0001))
	local mins = math.floor(s / 60)
	local rem = s % 60
	return string.format("%d:%02d", mins, rem)
end

local function sanitize_speed(spd: number?): number
	local v = spd or 1.0
	for _, s in SPEED_STEPS do
		if math.abs(v - s) < 0.02 then
			return s
		end
	end
	return 1.0
end

local function format_speed(spd: number): string
	return string.format("x%g", sanitize_speed(spd))
end

local function video_total_frames(it: BoardItem): number
	local dur = it.duration or 0
	local fps = it.fps or 30
	if dur <= 0 then
		return 1
	end
	return math.max(1, math.floor(dur * fps + 0.5))
end

local function pos_to_frame(it: BoardItem, pos: number): number
	local fps = it.fps or 30
	local total = video_total_frames(it)
	return clamp(math.floor(pos * fps + 0.0001), 0, total - 1)
end

local function make_stream_name(id: string, seq: number): string
	local safe = string.gsub(id, "[^%w_%-]", "_")
	return string.format("v%d_%s_%d", board_gen, safe, seq)
end

local function max_video_pos(it: BoardItem): number
	local dur = it.duration or 0
	if dur <= 0 then
		return 0
	end
	local fps = it.fps or 30
	return math.max(0, dur - 0.5 / fps)
end

local function current_video_pos(it: BoardItem): number
	local dur = it.duration or 0
	local base = it.pos or 0
	if it.playing and it.started_at then
		local spd = it.speed or 1.0
		local elapsed = math.max(0, os.clock() - it.started_at) * spd
		if dur > 0 then
			return (base + elapsed) % dur
		end
		return base + elapsed
	end
	if dur > 0 then
		return clamp(base, 0, dur)
	end
	return math.max(0, base)
end

local function screen_to_world(sx: number, sy: number): (number, number)
	return (sx - camera.pan_x) / camera.zoom, (sy - camera.pan_y) / camera.zoom
end

local function find_item_index(id: string?): number?
	if not id then
		return nil
	end
	for i, it in items do
		if it.id == id then
			return i
		end
	end
	return nil
end

local function selected_count(): number
	local n = 0
	for _, it in items do
		if selected_ids[it.id] then
			n += 1
		end
	end
	return n
end

local function sync_selection_facts()
	local n = 0
	local single_id: string? = nil
	local valid: { [string]: boolean } = {}
	for _, it in items do
		if selected_ids[it.id] then
			valid[it.id] = true
			n += 1
			single_id = it.id
		end
	end
	selected_ids = valid
	selected_id = if n == 1 then single_id else nil
	fact.sel_count = n
end

local function clear_all_selection()
	selected_ids = {}
	selected_id = nil
	fact.sel_count = 0
end

local function set_single_selection(id: string?)
	selected_ids = {}
	if id then
		selected_ids[id] = true
	end
	sync_selection_facts()
end

---------------------------------------------------------------------------
-- HUD pill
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
-- Publishing state to the scene
---------------------------------------------------------------------------

local function publish_camera()
	fact.pan_x = camera.pan_x
	fact.pan_y = camera.pan_y
	fact.zoom = camera.zoom
	text.zoom_label = format_zoom(camera.zoom)
end

---------------------------------------------------------------------------
-- Video playback streams & floating HUD sync
---------------------------------------------------------------------------

local function stop_vid_ticker()
	if vid_ticker ~= nil then
		cancel(vid_ticker)
		vid_ticker = nil
	end
end

-- Forward-declared so video HUD & ticker can refresh the filmstrip cleanly.
local publish_filmstrip: (fetch_chunks: boolean?) -> ()

local function film_viewport_w(): number
	return math.max(view_w - 40, 160)
end

local function film_max_scroll(it: BoardItem): number
	local total = video_total_frames(it)
	local total_w = total * FILM_STEP - FILM_GAP
	return math.max(0, total_w - film_viewport_w())
end

local function center_filmstrip_on(it: BoardItem, frame_idx: number)
	local vp_w = film_viewport_w()
	local target = frame_idx * FILM_STEP + FILM_CARD_W / 2 - vp_w / 2
	film_scroll_px = clamp(target, 0, film_max_scroll(it))
end

local function keep_frame_in_view(it: BoardItem, frame_idx: number)
	local vp_w = film_viewport_w()
	local left = frame_idx * FILM_STEP
	local right = left + FILM_CARD_W
	if left < film_scroll_px then
		film_scroll_px = clamp(left, 0, film_max_scroll(it))
	elseif right > film_scroll_px + vp_w then
		film_scroll_px = clamp(right - vp_w, 0, film_max_scroll(it))
	end
end

local function request_thumb_chunk(it: BoardItem, chunk_start: number)
	local total = video_total_frames(it)
	if chunk_start >= total then
		return
	end
	local abs_path = it.abs
	local chunk_end = math.min(total - 1, chunk_start + THUMB_CHUNK - 1)
	if film_thumbs.has_all(abs_path, chunk_start, chunk_end) then
		return
	end
	local fps = it.fps or 30
	film_thumbs.fetch(
		abs_path,
		chunk_start,
		{
			tostring(chunk_start),
			tostring(THUMB_CHUNK),
			string.format("%.4f", fps),
			tostring(total),
		},
		function()
			if frames_open then
				local idx = find_item_index(selected_id)
				local cur = if idx then items[idx] else nil
				if cur and cur.abs == abs_path then
					publish_filmstrip(false)
				end
			end
		end
	)
end

publish_filmstrip = function(fetch_chunks: boolean?)
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not frames_open or not it or not it.is_video then
		fact.frames_open = false
		fact.film_can_scroll = false
		fact.film_scroll_norm = 0
		fact.film_thumb_frac = 1
		film_item_id = nil
		film_last_active_frame = -1
		model.filmstrip = {}
		film_thumbs.show()
		return
	end

	local pos = current_video_pos(it)
	local cur_frame = pos_to_frame(it, pos)
	if film_item_id ~= it.id then
		film_item_id = it.id
		center_filmstrip_on(it, cur_frame)
	end

	local total = video_total_frames(it)
	local vp_w = film_viewport_w()
	local total_w = total * FILM_STEP - FILM_GAP
	local max_s = math.max(0, total_w - vp_w)
	film_scroll_px = clamp(film_scroll_px, 0, max_s)

	fact.frames_open = true
	fact.film_can_scroll = (max_s > 0.5)
	fact.film_thumb_frac = if total_w > 0 then clamp(vp_w / total_w, 0.06, 1) else 1
	fact.film_scroll_norm = if max_s > 0 then clamp(film_scroll_px / max_s, 0, 1) else 0

	local first_frame = math.max(0, math.floor(film_scroll_px / FILM_STEP))
	local vis_count = math.min(FILM_MAX_SLOTS, math.ceil(vp_w / FILM_STEP) + 2)
	local last_frame = math.min(total - 1, first_frame + vis_count - 1)
	film_thumbs.show(it.abs, first_frame, last_frame)

	local rows = {}
	for f = first_frame, last_frame do
		local thumb_path = film_thumbs.frame(it.abs, f)
		table.insert(rows, {
			key = string.format("%s_%d", it.id, f),
			frame = f,
			label = tostring(f + 1),
			x = f * FILM_STEP - film_scroll_px,
			pic = thumb_path or "",
			ready = (thumb_path ~= nil),
			active = (f == cur_frame),
		})
	end
	film_last_active_frame = cur_frame
	model.filmstrip = rows

	if fetch_chunks ~= false then
		local c0 = math.floor(first_frame / THUMB_CHUNK) * THUMB_CHUNK
		local c1 = math.floor(last_frame / THUMB_CHUNK) * THUMB_CHUNK
		local c = c0
		while c <= c1 do
			request_thumb_chunk(it, c)
			c += THUMB_CHUNK
		end
	end
end

local function sync_video_hud()
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		fact.sel_is_video = false
		fact.sel_playing = false
		fact.sel_speed_custom = false
		fact.vid_scrubbing = false
		if frames_open then
			frames_open = false
			publish_filmstrip(false)
		end
		stop_vid_ticker()
		return
	end

	local pos = current_video_pos(it)
	local dur = it.duration or 0
	local spd = it.speed or 1.0
	fact.sel_is_video = true
	fact.sel_playing = (it.playing == true)
	fact.sel_speed_custom = (math.abs(spd - 1.0) > 0.01)
	fact.sel_x = it.x
	fact.sel_y = it.y
	fact.sel_w = it.w
	fact.sel_h = it.h
	fact.sel_progress = if dur > 0 then clamp(pos / dur, 0, 1) else 0
	text.sel_time_label = format_timecode(pos)
	text.sel_speed_label = format_speed(spd)

	if frames_open then
		publish_filmstrip(true)
	end

	if it.playing and scrub == nil then
		if vid_ticker == nil then
			vid_ticker = every(50, function()
				local cur_idx = find_item_index(selected_id)
				local cur_it = if cur_idx then items[cur_idx] else nil
				if not cur_it or not cur_it.is_video or not cur_it.playing or scrub ~= nil then
					stop_vid_ticker()
					return
				end
				local p = current_video_pos(cur_it)
				local d = cur_it.duration or 0
				fact.sel_progress = if d > 0 then clamp(p / d, 0, 1) else 0
				text.sel_time_label = format_timecode(p)
				if frames_open then
					local cf = pos_to_frame(cur_it, p)
					if cf ~= film_last_active_frame then
						publish_filmstrip(false)
					end
				end
			end)
		end
	else
		stop_vid_ticker()
	end
end

local function close_video_stream(it: BoardItem)
	if it.pending_stream then
		pcall(stream.close, it.pending_stream)
		it.pending_stream = nil
	end
	if it.stream_name then
		pcall(stream.close, it.stream_name)
		it.stream_name = nil
	end
	it.stream_ready = false
end

local function close_all_video_streams()
	for _, it in items do
		if it.is_video then
			close_video_stream(it)
		end
	end
end

-- Forward-declared so stream swap callbacks can republish without flicker.
local publish_items: () -> ()

local function open_video_stream(it: BoardItem, build_args: (next_name: string, prev_name: string?) -> { string })
	if not it.is_video then
		return
	end
	local seq = (it.stream_seq or 0) + 1
	it.stream_seq = seq
	local next_name = make_stream_name(it.id, seq)
	local prev_name = it.stream_name
	local spawn_args = build_args(next_name, prev_name)

	-- First load: bind immediately so the scene paints frames as soon as they arrive.
	if not prev_name then
		it.stream_name = next_name
		it.pending_stream = nil
		it.stream_ready = false
		local target_id = it.id
		on("stream:" .. next_name, function(e)
			local idx = find_item_index(target_id)
			local cur = if idx then items[idx] else nil
			if not cur or cur.stream_name ~= next_name or cur.stream_ready then
				return
			end
			local state = if type(e) == "table" then e.state else nil
			if state == "live" or state == "ended" or state == "error" then
				cur.stream_ready = true
				publish_items()
			end
		end)
		stream.open(next_name, { spawn = spawn_args })
		return
	end

	-- Subsequent transitions (pause, play, scrub, step): double-buffer in a fresh
	-- stream slot and swap only once the new frame has arrived -> zero black flash.
	if it.pending_stream then
		pcall(stream.close, it.pending_stream)
		it.pending_stream = nil
	end
	it.pending_stream = next_name
	local target_id = it.id

	on("stream:" .. next_name, function(e)
		local idx = find_item_index(target_id)
		local cur = if idx then items[idx] else nil
		if not cur or cur.pending_stream ~= next_name then
			return
		end
		local state = if type(e) == "table" then e.state else nil
		local frames = if type(e) == "table" then (tonumber(e.frames) or 0) else 0
		if state == "live" or (state == "ended" and frames > 0) then
			local old_name = cur.stream_name
			cur.stream_name = next_name
			cur.pending_stream = nil
			cur.stream_ready = true
			publish_items()
			if old_name and old_name ~= next_name then
				pcall(stream.close, old_name)
			end
		elseif state == "error" or (state == "ended" and frames == 0) then
			cur.pending_stream = nil
			pcall(stream.close, next_name)
		end
	end)

	stream.open(next_name, { spawn = spawn_args })
end

local function start_video_play(it: BoardItem, from_pos: number)
	if not it.is_video then
		return
	end
	local dur = it.duration or 0
	local start_pos = if dur > 0 then (from_pos % dur) else math.max(0, from_pos)
	local spd = it.speed or 1.0
	it.playing = true
	it.pos = start_pos
	it.started_at = os.clock()
	open_video_stream(it, function(next_name)
		return {
			"python3",
			VIDEO_FEEDER,
			"play",
			it.abs,
			string.format("%.6f", start_pos),
			tostring(VIDEO_MAX_H),
			string.format("%g", spd),
			next_name,
		}
	end)
end

local function show_video_still(it: BoardItem, at_pos: number)
	if not it.is_video then
		return
	end
	local dur = it.duration or 0
	local pos = if dur > 0 then clamp(at_pos, 0, max_video_pos(it)) else math.max(0, at_pos)
	local was_playing = it.playing == true
	it.playing = false
	it.pos = pos
	it.started_at = nil
	open_video_stream(it, function(_, prev_name)
		local args = {
			"python3",
			VIDEO_FEEDER,
			"still",
			it.abs,
			string.format("%.6f", pos),
			tostring(VIDEO_MAX_H),
		}
		if was_playing and prev_name then
			table.insert(args, prev_name)
		end
		return args
	end)
end

publish_items = function()
	sync_selection_facts()
	local rows = {}
	for _, it in items do
		local pic_src = it.abs
		if it.is_video then
			if not it.stream_name then
				local seq = (it.stream_seq or 0) + 1
				it.stream_seq = seq
				it.stream_name = make_stream_name(it.id, seq)
			end
			pic_src = "stream:" .. (it.stream_name :: string)
		end
		table.insert(rows, {
			key = it.id,
			name = it.name,
			pic = pic_src,
			x = it.x,
			y = it.y,
			w = it.w,
			h = it.h,
			selected = (selected_ids[it.id] == true),
			is_video = (it.is_video == true),
			ready = if it.is_video then (it.stream_ready == true) else true,
		})
	end
	model.items = rows
	sync_video_hud()
end

local function set_drag_mode(mode: "none" | "pan" | "item" | "zooming" | "marquee")
	fact.drag_mode = mode
end

local function effective_appearance(): AppearanceMode
	return board_appearance_override or global_appearance
end

local function effective_show_grid(): boolean
	if board_grid_override ~= nil then
		return board_grid_override
	end
	return global_show_grid
end

local function publish_appearance()
	local mode = effective_appearance()
	fact.appearance = mode
	fact.show_grid = effective_show_grid()
	text.appearance_label = APPEARANCE_LABELS[mode] or "Matte"
end

local function update_doc_title()
	if current_file and current_file ~= "" then
		local name = string.match(current_file, "([^/]+)$") or current_file
		text.doc_title = "Pinboard · " .. name .. (if dirty then " •" else "")
	else
		text.doc_title = "Pinboard"
	end
end

local function helper_args(cmd: string, ...: string): { string }
	local args: { string } = { HELPER }
	if work_dir ~= "" then
		table.insert(args, "--dir")
		table.insert(args, work_dir)
	end
	table.insert(args, cmd)
	for _, a in { ... } do
		table.insert(args, a)
	end
	return args
end

---------------------------------------------------------------------------
-- Persistence (autosave/board.json + global settings.json + .pin archives)
---------------------------------------------------------------------------

local save_token = 0

local function serialize_board(): string
	local serialized_items = {}
	for _, it in items do
		local entry: { [string]: any } = {
			id = it.id,
			file = it.file,
			name = it.name,
			x = it.x,
			y = it.y,
			w = it.w,
			h = it.h,
		}
		if it.is_video then
			entry.is_video = true
			entry.duration = it.duration or 0
			entry.fps = it.fps or 30
			entry.playing = (it.playing == true)
			entry.pos = current_video_pos(it)
			if it.speed and math.abs(it.speed - 1.0) > 0.01 then
				entry.speed = it.speed
			end
		end
		table.insert(serialized_items, entry)
	end
	local payload: { [string]: any } = {
		version = 1,
		locked = canvas_locked,
		camera = {
			pan_x = camera.pan_x,
			pan_y = camera.pan_y,
			zoom = camera.zoom,
		},
		items = serialized_items,
	}
	if board_appearance_override ~= nil then
		payload.appearance = board_appearance_override
	end
	if board_grid_override ~= nil then
		payload.show_grid = board_grid_override
	end
	return json.encode(payload)
end

local function mark_dirty()
	if current_file ~= nil and not dirty then
		dirty = true
		update_doc_title()
	end
end

local function write_board_now(content_changed: boolean?)
	if not board_loaded then
		return
	end
	if content_changed ~= false then
		mark_dirty()
	end
	run("python3", helper_args("save"), nil, { input = serialize_board(), output = false })
end

local function write_settings_now()
	if not board_loaded then
		return
	end
	local kb_map: { [string]: { string } } = {}
	for i, def in KB_ACTIONS do
		local pair = keybindings[i]
		kb_map[def.id] = { pair[1] or "", pair[2] or "" }
	end
	local encoded = json.encode({
		version = 1,
		appearance = global_appearance,
		show_grid = global_show_grid,
		canvas_drag = global_canvas_drag,
		drag_zoom_mod = global_drag_zoom_mod,
		scroll_zoom_mod = global_scroll_zoom_mod,
		keybindings = kb_map,
	})
	run("python3", { HELPER, "save-settings" }, nil, { input = encoded, output = false })
end

local function schedule_save(content_changed: boolean?)
	if not board_loaded then
		return
	end
	if content_changed ~= false then
		mark_dirty()
	end
	save_token += 1
	local token = save_token
	after(SAVE_DEBOUNCE_MS, function()
		if token == save_token then
			write_board_now(false)
		end
	end)
end

local function apply_board_state(board: any)
	close_all_video_streams()
	undo_stack = {}
	redo_stack = {}
	board_gen += 1
	clear_all_selection()
	drag = nil
	scrub = nil
	fact.marquee_active = false
	frames_open = false
	film_item_id = nil
	film_scroll_px = 0
	film_thumbs.clear()
	fact.frames_open = false
	fact.vid_scrubbing = false
	model.filmstrip = {}
	stop_vid_ticker()
	set_drag_mode("none")
	canvas_locked = false
	board_appearance_override = nil
	board_grid_override = nil
	camera.pan_x = view_w / 2
	camera.pan_y = view_h / 2
	camera.zoom = 1.0
	items = {}

	if type(board) == "table" then
		if type(board.locked) == "boolean" then
			canvas_locked = board.locked
		end
		if type(board.appearance) == "string" and VALID_APPEARANCE[board.appearance] then
			board_appearance_override = board.appearance :: AppearanceMode
		end
		if type(board.show_grid) == "boolean" then
			board_grid_override = board.show_grid
		end
		if type(board.camera) == "table" then
			local px = tonumber(board.camera.pan_x)
			local py = tonumber(board.camera.pan_y)
			local z = tonumber(board.camera.zoom)
			if px and py and z and z > 0 then
				camera.pan_x = px
				camera.pan_y = py
				camera.zoom = clamp(z, MIN_ZOOM, MAX_ZOOM)
			end
		end
		local loaded: { BoardItem } = {}
		if type(board.items) == "table" then
			for _, raw in board.items do
				if #loaded >= MAX_ITEMS then
					break
				end
				if
					type(raw) == "table"
					and type(raw.id) == "string"
					and type(raw.file) == "string"
					and type(raw.abs) == "string"
				then
					local w = tonumber(raw.w) or 0
					local h = tonumber(raw.h) or 0
					if w > 0 and h > 0 then
						local is_vid = (raw.is_video == true)
						local item: BoardItem = {
							id = raw.id,
							file = raw.file,
							abs = raw.abs,
							name = if type(raw.name) == "string" and raw.name ~= "" then raw.name else raw.id,
							x = tonumber(raw.x) or 0,
							y = tonumber(raw.y) or 0,
							w = w,
							h = h,
						}
						if is_vid then
							item.is_video = true
							item.duration = tonumber(raw.duration) or 0
							item.fps = tonumber(raw.fps) or 30
							item.speed = sanitize_speed(tonumber(raw.speed))
							item.playing = if type(raw.playing) == "boolean" then raw.playing else true
							item.pos = tonumber(raw.pos) or 0
						end
						table.insert(loaded, item)
					end
				end
			end
		end
		items = loaded
	end

	fact.canvas_locked = canvas_locked
	publish_appearance()
	publish_camera()
	for _, it in items do
		if it.is_video then
			if it.playing then
				start_video_play(it, 0)
			else
				show_video_still(it, it.pos or 0)
			end
		end
	end
	publish_items()
	update_doc_title()
end

local function sync_load_ticker()
	local need_spin = file_loading or import_pill_visible
	if need_spin then
		if load_ticker == nil then
			load_spin_start = os.clock()
			fact.load_spin = 0
			load_ticker = every(16, function()
				if not file_loading and not import_pill_visible then
					if load_ticker ~= nil then
						cancel(load_ticker)
						load_ticker = nil
					end
					return
				end
				local elapsed = os.clock() - load_spin_start
				fact.load_spin = (elapsed / LOAD_SPIN_PERIOD_S) % 1.0
			end)
		end
	else
		if load_ticker ~= nil then
			cancel(load_ticker)
			load_ticker = nil
		end
	end
end

local function begin_file_load(title: string, subtitle: string): number
	file_load_gen += 1
	file_loading = true
	fact.file_loading = true
	text.load_title = title
	text.load_subtitle = subtitle
	-- Dismiss any open menu or active gesture while the board is loading.
	fact.menu_open = false
	fact.menu_page = "ctx"
	if kb_capture ~= nil then
		kb_capture = nil
		publish_keybindings()
	end
	drag = nil
	scrub = nil
	film_drag = nil
	fact.marquee_active = false
	fact.vid_scrubbing = false
	fact.film_dragging = false
	fact.film_drag_over_canvas = false
	model.film_ghost = {}
	set_drag_mode("none")
	sync_load_ticker()
	return file_load_gen
end

local function end_file_load(gen: number)
	if gen ~= file_load_gen then
		return
	end
	file_loading = false
	fact.file_loading = false
	sync_load_ticker()
end

local function begin_media_load(label: string)
	import_inflight += 1
	text.import_label = label
	if import_pill_visible then
		return
	end
	import_show_token += 1
	local token = import_show_token
	after(IMPORT_PILL_DELAY_MS, function()
		if token == import_show_token and import_inflight > 0 then
			import_pill_visible = true
			fact.import_loading = true
			sync_load_ticker()
		end
	end)
end

local function end_media_load()
	import_inflight = math.max(0, import_inflight - 1)
	if import_inflight == 0 then
		import_show_token += 1
		if import_pill_visible then
			import_pill_visible = false
			fact.import_loading = false
			sync_load_ticker()
		end
	end
end

local function open_pin_file(path: string, from_startup: boolean?)
	if trim(path) == "" then
		if from_startup then
			board_loaded = true
			fact.board_ready = true
		end
		return
	end
	local disp_name = display_filename(path)
	local gen = begin_file_load("Loading board…", disp_name)
	run("python3", { HELPER, "unpack", path }, function(out, code)
		if gen ~= file_load_gen then
			-- A later open took over: the board unpacked here is shown nowhere.
			local ok, res = pcall(json.decode, out or "")
			if ok and type(res) == "table" and type(res.dir) == "string" then
				sessions.retire(res.dir)
			end
			return
		end
		if from_startup then
			board_loaded = true
			fact.board_ready = true
		end
		if code ~= 0 or not out or out == "" then
			end_file_load(gen)
			if from_startup then
				publish_items()
				update_doc_title()
			end
			recents.refresh()
			show_hud("Could not open board")
			return
		end
		local ok, res = pcall(json.decode, out)
		if not ok or type(res) ~= "table" or res.ok ~= true or type(res.dir) ~= "string" then
			log("pinboard: unpack failed:", if ok and type(res) == "table" then res.error else out)
			end_file_load(gen)
			if from_startup then
				publish_items()
				update_doc_title()
			end
			recents.refresh()
			show_hud(if from_startup then "Could not open board" else "Invalid .pin file")
			return
		end
		local old_dir = work_dir
		work_dir = res.dir
		is_autosave = false
		current_file = if type(res.current_file) == "string" then res.current_file else path
		dirty = false
		if type(res.recents) == "table" then
			recents.apply(res.recents)
		end
		apply_board_state(res.board)
		end_file_load(gen)
		if old_dir ~= work_dir then
			sessions.retire(old_dir)
		end
		if not from_startup then
			local name = if type(res.name) == "string" and res.name ~= "" then res.name else disp_name
			show_hud("Opened " .. name)
		end
	end)
end

local function load_board()
	run("python3", { HELPER, "init", "--defer-open" }, function(out, code)
		if code ~= 0 or not out or out == "" then
			board_loaded = true
			fact.board_ready = true
			publish_appearance()
			publish_camera()
			publish_items()
			update_doc_title()
			return
		end
		local ok, data = pcall(json.decode, out)
		if not ok or type(data) ~= "table" then
			board_loaded = true
			fact.board_ready = true
			publish_appearance()
			publish_camera()
			publish_items()
			update_doc_title()
			return
		end
		if type(data.dir) == "string" then
			work_dir = data.dir
		end
		if type(data.is_autosave) == "boolean" then
			is_autosave = data.is_autosave
		end
		if type(data.current_file) == "string" and data.current_file ~= "" then
			current_file = data.current_file
		else
			current_file = nil
		end
		if type(data.recents) == "table" then
			recents.apply(data.recents)
		end
		dirty = false
		local settings = data.settings
		if type(settings) == "table" then
			if type(settings.appearance) == "string" and VALID_APPEARANCE[settings.appearance] then
				global_appearance = settings.appearance :: AppearanceMode
			end
			if type(settings.show_grid) == "boolean" then
				global_show_grid = settings.show_grid
			end
			if type(settings.canvas_drag) == "string" and VALID_CANVAS_DRAG[settings.canvas_drag] then
				global_canvas_drag = settings.canvas_drag
			end
			if type(settings.drag_zoom_mod) == "string" and VALID_DRAG_ZOOM_MOD[settings.drag_zoom_mod] then
				global_drag_zoom_mod = settings.drag_zoom_mod
			end
			if type(settings.scroll_zoom_mod) == "string" and VALID_SCROLL_ZOOM_MOD[settings.scroll_zoom_mod] then
				global_scroll_zoom_mod = settings.scroll_zoom_mod
			end
			if type(settings.keybindings) == "table" then
				for id, pair in settings.keybindings do
					local idx = KB_INDEX_BY_ID[id]
					if idx and type(pair) == "table" then
						local p1 = if type(pair[1]) == "string" then string.lower(pair[1]) else ""
						local p2 = if type(pair[2]) == "string" then string.lower(pair[2]) else ""
						if p1 == "space" or p1 == "escape" then
							p1 = ""
						end
						if p2 == "space" or p2 == "escape" or p2 == p1 then
							p2 = ""
						end
						keybindings[idx] = { p1, p2 }
					end
				end
			end
		end
		publish_keybindings()
		publish_appearance()

		if type(data.pending_open_file) == "string" and data.pending_open_file ~= "" then
			publish_camera()
			local pending_name = if type(data.pending_open_name) == "string" and data.pending_open_name ~= ""
				then data.pending_open_name
				else display_filename(data.pending_open_file)
			text.doc_title = "Pinboard · " .. pending_name
			open_pin_file(data.pending_open_file, true)
			return
		end

		board_loaded = true
		fact.board_ready = true
		apply_board_state(data.board)
		if type(data.open_error) == "string" and data.open_error ~= "" then
			log("pinboard: failed to open .pin on startup:", data.open_error)
			show_hud("Could not open board")
		end
	end)
end

local save_in_flight = false
local function save_to_pin(dest_path: string)
	if trim(dest_path) == "" or save_in_flight then
		return
	end
	save_in_flight = true
	local was_autosave = is_autosave
	local encoded = serialize_board()
	local pack_dir = work_dir
	sessions.reading(pack_dir)
	run("python3", helper_args("pack", dest_path), function(out, code)
		save_in_flight = false
		sessions.done_reading(pack_dir)
		if code ~= 0 or not out or out == "" then
			show_hud("Could not save board")
			return
		end
		local ok, res = pcall(json.decode, out)
		if not ok or type(res) ~= "table" or res.ok ~= true or type(res.path) ~= "string" then
			log("pinboard: pack failed:", if ok and type(res) == "table" then res.error else out)
			show_hud("Could not save board")
			return
		end
		local name = if type(res.name) == "string" and res.name ~= "" then res.name else "board.pin"
		-- Another board opened while this one was saved: the file is written,
		-- but it is not the board on screen, whose path and state stay as
		-- they are (or the next Ctrl+S would write it over this file).
		if work_dir ~= pack_dir then
			if type(res.recents) == "table" then
				recents.apply(res.recents)
			end
			show_hud("Saved " .. name)
			return
		end
		current_file = res.path
		dirty = false
		if type(res.recents) == "table" then
			recents.apply(res.recents)
		end
		update_doc_title()
		show_hud("Saved " .. name)

		-- Detach from autosave/ once saved to an explicit .pin file so future
		-- edits or deletes in this document never mutate the scratchpad.
		if was_autosave then
			is_autosave = false
			run("python3", helper_args("clone-session"), function(cout, ccode)
				if ccode == 0 and cout and cout ~= "" then
					local cok, cres = pcall(json.decode, cout)
					if cok and type(cres) == "table" and cres.ok == true and type(cres.dir) == "string" then
						-- Another board opened meanwhile: the copy is of no use.
						if work_dir ~= pack_dir then
							sessions.retire(cres.dir)
							return
						end
						work_dir = cres.dir
						for _, it in items do
							it.abs = work_dir .. "/" .. it.file
						end
						publish_items()
					end
				end
			end)
		end
	end, { input = encoded })
end

---------------------------------------------------------------------------
-- Camera operations
---------------------------------------------------------------------------

local function zoom_at(new_zoom: number, ax: number, ay: number)
	local old_z = camera.zoom
	local clamped = clamp(new_zoom, MIN_ZOOM, MAX_ZOOM)
	if math.abs(clamped - old_z) < 1e-6 then
		return
	end
	local ratio = clamped / old_z
	camera.pan_x = ax - (ax - camera.pan_x) * ratio
	camera.pan_y = ay - (ay - camera.pan_y) * ratio
	camera.zoom = clamped
	publish_camera()
	show_hud(format_zoom(camera.zoom))
	schedule_save()
end

local function reset_view(w: number, h: number)
	view_w = w
	view_h = h
	camera.zoom = 1.0
	camera.pan_x = w / 2
	camera.pan_y = h / 2
	publish_camera()
	show_hud("100%")
	schedule_save()
end

local function fit_view(w: number, h: number)
	view_w = w
	view_h = h
	if #items == 0 then
		reset_view(w, h)
		return
	end
	local min_x, min_y = math.huge, math.huge
	local max_x, max_y = -math.huge, -math.huge
	for _, it in items do
		if it.x < min_x then
			min_x = it.x
		end
		if it.y < min_y then
			min_y = it.y
		end
		if it.x + it.w > max_x then
			max_x = it.x + it.w
		end
		if it.y + it.h > max_y then
			max_y = it.y + it.h
		end
	end
	local bw = math.max(max_x - min_x, 1)
	local bh = math.max(max_y - min_y, 1)
	local pad = 48
	local avail_w = math.max(w - pad * 2, 64)
	local avail_h = math.max(h - pad * 2, 64)
	local z = clamp(math.min(avail_w / bw, avail_h / bh), MIN_ZOOM, MAX_ZOOM)
	local cx = (min_x + max_x) / 2
	local cy = (min_y + max_y) / 2
	camera.zoom = z
	camera.pan_x = w / 2 - cx * z
	camera.pan_y = h / 2 - cy * z
	publish_camera()
	show_hud("Fit · " .. format_zoom(camera.zoom))
	schedule_save()
end

---------------------------------------------------------------------------
-- Undo / Redo history
---------------------------------------------------------------------------

local function capture_snapshot(label: string): HistorySnapshot
	local snap_items: { ItemSnapshot } = {}
	for _, it in items do
		local entry: ItemSnapshot = {
			id = it.id,
			file = it.file,
			abs = it.abs,
			name = it.name,
			x = it.x,
			y = it.y,
			w = it.w,
			h = it.h,
		}
		if it.is_video then
			entry.is_video = true
			entry.duration = it.duration or 0
			entry.fps = it.fps or 30
			entry.speed = it.speed
			entry.playing = (it.playing == true)
			entry.pos = current_video_pos(it)
		end
		table.insert(snap_items, entry)
	end
	local snap_sel: { [string]: boolean } = {}
	for id, v in selected_ids do
		if v then
			snap_sel[id] = true
		end
	end
	return {
		label = label,
		items = snap_items,
		selected_ids = snap_sel,
	}
end

local function is_file_referenced(rel: string): boolean
	for _, it in items do
		if it.file == rel then
			return true
		end
	end
	for _, snap in undo_stack do
		for _, it in snap.items do
			if it.file == rel then
				return true
			end
		end
	end
	for _, snap in redo_stack do
		for _, it in snap.items do
			if it.file == rel then
				return true
			end
		end
	end
	return false
end

local function prune_unreferenced_files(candidates: { [string]: boolean })
	for rel, _ in candidates do
		if rel ~= "" and not is_file_referenced(rel) then
			run("python3", helper_args("delete-file", rel), nil, { output = false })
		end
	end
end

local function push_undo(snap: HistorySnapshot)
	local dropped_files: { [string]: boolean } = {}
	for _, rs in redo_stack do
		for _, it in rs.items do
			dropped_files[it.file] = true
		end
	end
	redo_stack = {}
	table.insert(undo_stack, snap)
	while #undo_stack > MAX_HISTORY do
		local evicted = table.remove(undo_stack, 1)
		if evicted then
			for _, it in evicted.items do
				dropped_files[it.file] = true
			end
		end
	end
	prune_unreferenced_files(dropped_files)
end

local function restore_snapshot(snap: HistorySnapshot)
	if drag and drag.mode == "item" then
		drag = nil
		set_drag_mode("none")
	end

	local existing_by_id: { [string]: BoardItem } = {}
	for _, it in items do
		existing_by_id[it.id] = it
	end

	local target_ids: { [string]: boolean } = {}
	for _, s in snap.items do
		target_ids[s.id] = true
	end

	-- Close streams only for videos disappearing from the canvas.
	for _, it in items do
		if it.is_video and not target_ids[it.id] then
			close_video_stream(it)
			if scrub and scrub.item_id == it.id then
				scrub = nil
				fact.vid_scrubbing = false
			end
		end
	end

	local next_items: { BoardItem } = {}
	local newly_restored_videos: { BoardItem } = {}
	for _, s in snap.items do
		local prev = existing_by_id[s.id]
		if prev then
			prev.x = s.x
			prev.y = s.y
			prev.w = s.w
			prev.h = s.h
			table.insert(next_items, prev)
		else
			local abs_path = if work_dir ~= "" then (work_dir .. "/" .. s.file) else s.abs
			local restored: BoardItem = {
				id = s.id,
				file = s.file,
				abs = abs_path,
				name = s.name,
				x = s.x,
				y = s.y,
				w = s.w,
				h = s.h,
			}
			if s.is_video then
				restored.is_video = true
				restored.duration = s.duration or 0
				restored.fps = s.fps or 30
				restored.speed = sanitize_speed(s.speed)
				restored.playing = (s.playing == true)
				restored.pos = s.pos or 0
				table.insert(newly_restored_videos, restored)
			end
			table.insert(next_items, restored)
		end
	end

	items = next_items
	-- The thumbnails of the videos no item shows any more (as delete_selected).
	film_thumbs.retain(items)
	selected_ids = {}
	for id, v in snap.selected_ids do
		if v and target_ids[id] then
			selected_ids[id] = true
		end
	end

	for _, vid in newly_restored_videos do
		if vid.playing then
			start_video_play(vid, vid.pos or 0)
		else
			show_video_still(vid, vid.pos or 0)
		end
	end

	publish_items()
	write_board_now()
end

local function undo_last()
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	if #undo_stack == 0 then
		show_hud("Nothing to undo")
		return
	end
	local snap = table.remove(undo_stack)
	if not snap then
		return
	end
	table.insert(redo_stack, capture_snapshot(snap.label))
	restore_snapshot(snap)
	show_hud("Undid " .. string.lower(snap.label))
end

local function redo_last()
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	if #redo_stack == 0 then
		show_hud("Nothing to redo")
		return
	end
	local snap = table.remove(redo_stack)
	if not snap then
		return
	end
	table.insert(undo_stack, capture_snapshot(snap.label))
	restore_snapshot(snap)
	show_hud("Redid " .. string.lower(snap.label))
end

---------------------------------------------------------------------------
-- Adding & deleting items
---------------------------------------------------------------------------

local function placement_screen_point(): (number, number)
	if mouse.over and mouse.x and mouse.y then
		return mouse.x, mouse.y
	end
	return view_w / 2, view_h / 2
end

local function add_item(item: BoardItem, announce: string?)
	if #items >= MAX_ITEMS then
		show_hud("Board is full (" .. MAX_ITEMS .. " items)")
		return
	end
	if item.is_video then
		item.playing = true
		item.pos = 0
		start_video_play(item, 0)
	end
	table.insert(items, item)
	set_single_selection(item.id)
	publish_items()
	write_board_now()
	if announce then
		show_hud(announce)
	end
end

local function import_paths(paths: { string }, anchor_sx: number, anchor_sy: number)
	if #paths == 0 then
		return
	end
	local base_wx, base_wy = screen_to_world(anchor_sx, anchor_sy)
	local start_gen = board_gen
	local total = #paths
	local pending = total
	local added = 0
	local added_videos = 0
	local pushed_undo = false
	begin_media_load(if total == 1 then ("Loading " .. display_filename(paths[1]) .. "…") else ("Loading " .. total .. " files…"))

	for idx, raw_path in paths do
		local id = next_id()
		local offset = (idx - 1) * CASCADE_WORLD
		run("python3", helper_args("import-file", raw_path, id), function(out, code)
			pending -= 1
			if start_gen ~= board_gen then
				if pending == 0 then
					end_media_load()
				end
				return
			end
			if code == 0 and out and out ~= "" then
				local ok, res = pcall(json.decode, out)
				if ok and type(res) == "table" and res.ok == true then
					local w = tonumber(res.w) or 0
					local h = tonumber(res.h) or 0
					if w > 0 and h > 0 then
						if not pushed_undo and #items < MAX_ITEMS then
							push_undo(capture_snapshot("Import"))
							pushed_undo = true
						end
						added += 1
						local is_vid = (res.is_video == true)
						if is_vid then
							added_videos += 1
						end
						local new_item: BoardItem = {
							id = id,
							file = res.rel,
							abs = res.abs,
							name = if type(res.name) == "string" and res.name ~= "" then res.name else id,
							x = base_wx - w / 2 + offset,
							y = base_wy - h / 2 + offset,
							w = w,
							h = h,
						}
						if is_vid then
							new_item.is_video = true
							new_item.duration = tonumber(res.duration) or 0
							new_item.fps = tonumber(res.fps) or 30
						end
						add_item(new_item, nil)
					end
				end
			end
			if pending > 0 and total > 1 then
				text.import_label = string.format("Loading %d / %d…", total - pending, total)
			elseif pending == 0 then
				end_media_load()
				if added == 1 then
					show_hud(if added_videos == 1 then "Added video" else "Added image")
				elseif added > 1 then
					if added_videos == added then
						show_hud("Added " .. added .. " videos")
					elseif added_videos == 0 then
						show_hud("Added " .. added .. " images")
					else
						show_hud("Added " .. added .. " items")
					end
				else
					show_hud("No supported media found")
				end
			end
		end)
	end
end

local function paste_fallback_pleamar(sx: number, sy: number)
	-- Fallback when wl-paste is unavailable (e.g. non-Wayland sessions):
	-- call clipboard.image.save directly without double-decoding via clipboard.image.
	if work_dir ~= "" then
		local id = next_id()
		local rel = "images/" .. id .. ".png"
		local abs_path = work_dir .. "/" .. rel
		local ok_save = pcall(sys.call, "clipboard.image.save", abs_path)
		if ok_save then
			local wx, wy = screen_to_world(sx, sy)
			run("python3", { HELPER, "probe", abs_path }, function(out, code)
				if code == 0 and out and out ~= "" then
					local ok_j, res = pcall(json.decode, out)
					if ok_j and type(res) == "table" and res.ok == true then
						local iw = tonumber(res.w) or 0
						local ih = tonumber(res.h) or 0
						if iw > 0 and ih > 0 then
							if #items < MAX_ITEMS then
								push_undo(capture_snapshot("Paste"))
							end
							add_item({
								id = id,
								file = rel,
								abs = abs_path,
								name = id .. ".png",
								x = wx - iw / 2,
								y = wy - ih / 2,
								w = iw,
								h = ih,
							}, "Pasted image")
							return
						end
					end
				end
				run("python3", helper_args("delete-file", rel), nil, { output = false })
				show_hud("Could not read pasted image")
			end)
			return
		end
	end

	-- Copied image file URIs from a file manager.
	local ok_uris, uris = pcall(sys.ask, "clipboard.uris")
	if ok_uris and type(uris) == "table" and #uris > 0 then
		local list: { string } = {}
		for _, u in uris do
			if type(u) == "string" and trim(u) ~= "" then
				table.insert(list, trim(u))
			end
		end
		if #list > 0 then
			import_paths(list, sx, sy)
			return
		end
	end

	-- Plain-text local file paths or file:// URIs on the clipboard.
	local ok_txt, clip_text = pcall(sys.ask, "clipboard")
	if ok_txt and type(clip_text) == "string" and trim(clip_text) ~= "" then
		local candidates: { string } = {}
		for line in string.gmatch(clip_text, "[^\r\n]+") do
			local s = trim(line)
			if s ~= "" and string.sub(s, 1, 1) ~= "#" then
				if string.sub(s, 1, 7) == "file://" or string.sub(s, 1, 1) == "/" or string.sub(s, 1, 2) == "~/" then
					table.insert(candidates, s)
				end
			end
		end
		if #candidates > 0 then
			import_paths(candidates, sx, sy)
			return
		end
	end

	show_hud("No image in clipboard")
end

local paste_busy = false
local function paste_from_clipboard(w: number, h: number)
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	if paste_busy then
		return
	end
	paste_busy = true
	after(120, function()
		paste_busy = false
	end)
	view_w = w
	view_h = h
	local sx, sy = placement_screen_point()
	local base_wx, base_wy = screen_to_world(sx, sy)
	local base_id = next_id()

	-- Prefer async lossless Wayland clipboard read via wl-paste (avoids
	-- synchronous PNG re-encoding and Luau's 2 s handler cutoff on large screenshots).
	local start_gen = board_gen
	begin_media_load("Loading clipboard…")
	run("python3", helper_args("paste-clipboard", base_id), function(out, code)
		end_media_load()
		if start_gen ~= board_gen then
			return
		end
		if code == 0 and out and out ~= "" then
			local ok_j, res = pcall(json.decode, out)
			if ok_j and type(res) == "table" and res.ok == true and type(res.items) == "table" then
				local added = 0
				local added_videos = 0
				local pushed_undo = false
				for idx, raw in res.items do
					local iw = tonumber(raw.w) or 0
					local ih = tonumber(raw.h) or 0
					if iw > 0 and ih > 0 and type(raw.rel) == "string" and type(raw.abs) == "string" then
						if not pushed_undo and #items < MAX_ITEMS then
							push_undo(capture_snapshot("Paste"))
							pushed_undo = true
						end
						local offset = (idx - 1) * CASCADE_WORLD
						added += 1
						local is_vid = (raw.is_video == true)
						if is_vid then
							added_videos += 1
						end
						local pasted: BoardItem = {
							id = if type(raw.id) == "string" then raw.id else next_id(),
							file = raw.rel,
							abs = raw.abs,
							name = if type(raw.name) == "string" and raw.name ~= "" then raw.name else base_id,
							x = base_wx - iw / 2 + offset,
							y = base_wy - ih / 2 + offset,
							w = iw,
							h = ih,
						}
						if is_vid then
							pasted.is_video = true
							pasted.duration = tonumber(raw.duration) or 0
							pasted.fps = tonumber(raw.fps) or 30
						end
						add_item(pasted, nil)
					end
				end
				if added == 1 then
					show_hud(if added_videos == 1 then "Pasted video" else "Pasted image")
					return
				elseif added > 1 then
					if added_videos == added then
						show_hud("Pasted " .. added .. " videos")
					elseif added_videos == 0 then
						show_hud("Pasted " .. added .. " images")
					else
						show_hud("Pasted " .. added .. " items")
					end
					return
				end
			elseif ok_j and type(res) == "table" and res.reason and res.reason ~= "no_wl_paste" then
				log("pinboard: wl-paste:", res.reason, res.detail or "")
			end
		end
		paste_fallback_pleamar(sx, sy)
	end)
end

local function copy_selected()
	-- When the frame timeline is open for the selected video, Ctrl+C copies
	-- the currently active frame as a full-resolution lossless PNG image.
	if frames_open and selected_id then
		local idx = find_item_index(selected_id)
		local it = if idx then items[idx] else nil
		if it and it.is_video and it.abs ~= "" then
			local pos = current_video_pos(it)
			local frame_idx = pos_to_frame(it, pos)
			local fps = it.fps or 30
			local exact_sec = clamp(frame_idx / fps, 0, max_video_pos(it))
			run(
				"python3",
				{ VIDEO_FEEDER, "copy-frame", it.abs, string.format("%.6f", exact_sec) },
				function(out, code)
					if code == 0 and out and out ~= "" then
						local ok_j, res = pcall(json.decode, out)
						if ok_j and type(res) == "table" and res.ok == true then
							show_hud("Copied frame #" .. tostring(frame_idx + 1))
							return
						end
					end
					show_hud("Could not copy frame")
				end
			)
			return
		end
	end

	local paths: { string } = {}
	local vid_count = 0
	for _, it in items do
		if selected_ids[it.id] and it.abs ~= "" then
			table.insert(paths, it.abs)
			if it.is_video then
				vid_count += 1
			end
		end
	end
	if #paths == 0 then
		return
	end
	local count = #paths
	run("python3", helper_args("copy-clipboard"), function(out, code)
		if code == 0 and out and out ~= "" then
			local ok_j, res = pcall(json.decode, out)
			if ok_j and type(res) == "table" and res.ok == true then
				if count == 1 then
					show_hud(if vid_count == 1 then "Copied video" else "Copied image")
				elseif vid_count == count then
					show_hud("Copied " .. count .. " videos")
				elseif vid_count == 0 then
					show_hud("Copied " .. count .. " images")
				else
					show_hud("Copied " .. count .. " items")
				end
				return
			end
		end
		show_hud("Could not copy to clipboard")
	end, { input = json.encode(paths) })
end

local function delete_selected()
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	local removed_list: { BoardItem } = {}
	local kept: { BoardItem } = {}
	for _, it in items do
		if selected_ids[it.id] then
			table.insert(removed_list, it)
		else
			table.insert(kept, it)
		end
	end
	if #removed_list == 0 then
		return
	end
	push_undo(capture_snapshot("Delete"))
	items = kept
	clear_all_selection()
	-- The thumbnails of the videos no item shows any more.
	film_thumbs.retain(items)
	for _, removed in removed_list do
		if removed.is_video then
			close_video_stream(removed)
			if scrub and scrub.item_id == removed.id then
				scrub = nil
				fact.vid_scrubbing = false
			end
		end
	end
	if drag and drag.mode == "item" then
		drag = nil
		set_drag_mode("none")
	end
	publish_items()
	write_board_now()
	if #removed_list == 1 then
		show_hud("Deleted")
	else
		show_hud("Deleted " .. #removed_list .. " items")
	end
end

local ALIGN_GAP = 1
local ALIGN_OVERLAP_EPS = 1e-3

local function align_selected(dir: number)
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	type AlignEntry = { item: BoardItem, order: number }
	local sel: { AlignEntry } = {}
	for idx, it in items do
		if selected_ids[it.id] then
			table.insert(sel, { item = it, order = idx })
		end
	end
	if #sel < 2 then
		return
	end

	local pre_snap = capture_snapshot("Align")
	local changed = false
	local label = ""

	if dir == 0 then
		-- Align left: pull left toward min_x while respecting vertically overlapping items.
		local min_x = sel[1].item.x
		for i = 2, #sel do
			if sel[i].item.x < min_x then
				min_x = sel[i].item.x
			end
		end
		table.sort(sel, function(a, b)
			if math.abs(a.item.x - b.item.x) > ALIGN_OVERLAP_EPS then
				return a.item.x < b.item.x
			end
			if math.abs(a.item.y - b.item.y) > ALIGN_OVERLAP_EPS then
				return a.item.y < b.item.y
			end
			return a.order < b.order
		end)
		local placed: { BoardItem } = {}
		for _, entry in sel do
			local it = entry.item
			local nx = min_x
			for _, p in placed do
				if it.y < p.y + p.h - ALIGN_OVERLAP_EPS and it.y + it.h > p.y + ALIGN_OVERLAP_EPS then
					local after_p = p.x + p.w + ALIGN_GAP
					if after_p > nx then
						nx = after_p
					end
				end
			end
			if math.abs(it.x - nx) > 1e-6 then
				it.x = nx
				changed = true
			end
			table.insert(placed, it)
		end
		label = "Aligned left"
	elseif dir == 1 then
		-- Align right: pull right toward max_r while respecting vertically overlapping items.
		local max_r = sel[1].item.x + sel[1].item.w
		for i = 2, #sel do
			local r = sel[i].item.x + sel[i].item.w
			if r > max_r then
				max_r = r
			end
		end
		table.sort(sel, function(a, b)
			local ra = a.item.x + a.item.w
			local rb = b.item.x + b.item.w
			if math.abs(ra - rb) > ALIGN_OVERLAP_EPS then
				return ra > rb
			end
			if math.abs(a.item.y - b.item.y) > ALIGN_OVERLAP_EPS then
				return a.item.y < b.item.y
			end
			return a.order < b.order
		end)
		local placed: { BoardItem } = {}
		for _, entry in sel do
			local it = entry.item
			local nr = max_r
			for _, p in placed do
				if it.y < p.y + p.h - ALIGN_OVERLAP_EPS and it.y + it.h > p.y + ALIGN_OVERLAP_EPS then
					local before_p = p.x - ALIGN_GAP
					if before_p < nr then
						nr = before_p
					end
				end
			end
			local nx = nr - it.w
			if math.abs(it.x - nx) > 1e-6 then
				it.x = nx
				changed = true
			end
			table.insert(placed, it)
		end
		label = "Aligned right"
	elseif dir == 2 then
		-- Align top: pull up toward min_y while respecting horizontally overlapping items.
		local min_y = sel[1].item.y
		for i = 2, #sel do
			if sel[i].item.y < min_y then
				min_y = sel[i].item.y
			end
		end
		table.sort(sel, function(a, b)
			if math.abs(a.item.y - b.item.y) > ALIGN_OVERLAP_EPS then
				return a.item.y < b.item.y
			end
			if math.abs(a.item.x - b.item.x) > ALIGN_OVERLAP_EPS then
				return a.item.x < b.item.x
			end
			return a.order < b.order
		end)
		local placed: { BoardItem } = {}
		for _, entry in sel do
			local it = entry.item
			local ny = min_y
			for _, p in placed do
				if it.x < p.x + p.w - ALIGN_OVERLAP_EPS and it.x + it.w > p.x + ALIGN_OVERLAP_EPS then
					local below_p = p.y + p.h + ALIGN_GAP
					if below_p > ny then
						ny = below_p
					end
				end
			end
			if math.abs(it.y - ny) > 1e-6 then
				it.y = ny
				changed = true
			end
			table.insert(placed, it)
		end
		label = "Aligned top"
	elseif dir == 3 then
		-- Align bottom: pull down toward max_b while respecting horizontally overlapping items.
		local max_b = sel[1].item.y + sel[1].item.h
		for i = 2, #sel do
			local b = sel[i].item.y + sel[i].item.h
			if b > max_b then
				max_b = b
			end
		end
		table.sort(sel, function(a, b)
			local ba = a.item.y + a.item.h
			local bb = b.item.y + b.item.h
			if math.abs(ba - bb) > ALIGN_OVERLAP_EPS then
				return ba > bb
			end
			if math.abs(a.item.x - b.item.x) > ALIGN_OVERLAP_EPS then
				return a.item.x < b.item.x
			end
			return a.order < b.order
		end)
		local placed: { BoardItem } = {}
		for _, entry in sel do
			local it = entry.item
			local nb = max_b
			for _, p in placed do
				if it.x < p.x + p.w - ALIGN_OVERLAP_EPS and it.x + it.w > p.x + ALIGN_OVERLAP_EPS then
					local above_p = p.y - ALIGN_GAP
					if above_p < nb then
						nb = above_p
					end
				end
			end
			local ny = nb - it.h
			if math.abs(it.y - ny) > 1e-6 then
				it.y = ny
				changed = true
			end
			table.insert(placed, it)
		end
		label = "Aligned bottom"
	else
		return
	end

	if changed then
		push_undo(pre_snap)
		publish_items()
		write_board_now()
	end
	show_hud(label)
end

---------------------------------------------------------------------------
-- Pointer & drag handling
---------------------------------------------------------------------------

local function start_pan(px: number, py: number)
	drag = {
		mode = "pan",
		start_px = px,
		start_py = py,
		start_pan_x = camera.pan_x,
		start_pan_y = camera.pan_y,
		start_zoom = camera.zoom,
		moved = false,
	}
	set_drag_mode("pan")
end

local function start_zoom_drag(px: number, py: number)
	drag = {
		mode = "zooming",
		start_px = px,
		start_py = py,
		start_pan_x = camera.pan_x,
		start_pan_y = camera.pan_y,
		start_zoom = camera.zoom,
		moved = false,
	}
	set_drag_mode("zooming")
end

local function start_marquee(px: number, py: number, additive: boolean)
	local base: { [string]: boolean } = {}
	if additive then
		for id, v in selected_ids do
			if v then
				base[id] = true
			end
		end
	else
		clear_all_selection()
		publish_items()
	end
	fact.marquee_active = true
	fact.marquee_x = px
	fact.marquee_y = py
	fact.marquee_w = 0
	fact.marquee_h = 0
	drag = {
		mode = "marquee",
		start_px = px,
		start_py = py,
		start_pan_x = camera.pan_x,
		start_pan_y = camera.pan_y,
		start_zoom = camera.zoom,
		marquee_base = base,
		moved = false,
	}
	set_drag_mode("marquee")
end

local function is_drag_zoom_held(alt: boolean, shift: boolean, ctrl: boolean): boolean
	if global_drag_zoom_mod == "alt" then
		return alt
	elseif global_drag_zoom_mod == "ctrl" then
		return ctrl
	elseif global_drag_zoom_mod == "shift" then
		return shift
	end
	return false
end

on("canvas_press", function(p)
	local px = tonumber(arg(p, "px", 1)) or 0
	local py = tonumber(arg(p, "py", 2)) or 0
	local alt = (tonumber(arg(p, "alt", 3)) or 0) > 0
	local shift = (tonumber(arg(p, "shift", 4)) or 0) > 0
	local ctrl = (tonumber(arg(p, "ctrl", 5)) or 0) > 0

	if is_drag_zoom_held(alt, shift, ctrl) then
		start_zoom_drag(px, py)
		return
	end
	if global_canvas_drag == "select" and not canvas_locked then
		start_marquee(px, py, shift)
		return
	end
	if (shift or ctrl) and not canvas_locked then
		start_marquee(px, py, shift)
		return
	end
	if selected_count() > 0 then
		clear_all_selection()
		publish_items()
	end
	start_pan(px, py)
end)

local function finish_middle_pan()
	local d = drag
	if not d or d.mode ~= "pan" or not d.middle then
		return
	end
	drag = nil
	set_drag_mode("none")
	if d.moved then
		write_board_now(false)
	end
end

local function apply_middle_pan_pos(px: number, py: number)
	local d = drag
	if not d or d.mode ~= "pan" or not d.middle then
		return
	end
	local nx = d.start_pan_x + (px - d.start_px)
	local ny = d.start_pan_y + (py - d.start_py)
	if nx ~= camera.pan_x or ny ~= camera.pan_y then
		d.moved = true
		camera.pan_x = nx
		camera.pan_y = ny
		publish_camera()
	end
end

on("pan_press", function(p)
	if drag and drag.middle then
		finish_middle_pan()
		return
	end
	local px = tonumber(arg(p, "px", 1)) or 0
	local py = tonumber(arg(p, "py", 2)) or 0
	start_pan(px, py)
end)

on("middle_pan_press", function(p)
	local px = tonumber(arg(p, "px", 1)) or 0
	local py = tonumber(arg(p, "py", 2)) or 0
	start_pan(px, py)
	if drag then
		drag.middle = true
		drag.seen_down = (mouse.middle == true)
		drag.started_at = os.clock()
		drag.released_at = nil
	end
end)

on("frame", function()
	local d = drag
	if not d or d.mode ~= "pan" or not d.middle then
		return
	end
	local now = os.clock()
	if mouse.middle then
		d.seen_down = true
		d.released_at = nil
	elseif d.seen_down then
		if d.released_at == nil then
			d.released_at = now
		elseif now - d.released_at >= 0.05 then
			finish_middle_pan()
			return
		end
	elseif d.started_at ~= nil and (now - d.started_at > 0.25) then
		finish_middle_pan()
		return
	end
	if mouse.x and mouse.y then
		apply_middle_pan_pos(mouse.x, mouse.y)
	end
end)

on("middle_pan_move", function(p)
	local px = tonumber(arg(p, "px", 1))
	local py = tonumber(arg(p, "py", 2))
	if px and py then
		apply_middle_pan_pos(px, py)
	end
end)

on("zoom_press", function(p)
	local px = tonumber(arg(p, "px", 1)) or 0
	local py = tonumber(arg(p, "py", 2)) or 0
	start_zoom_drag(px, py)
end)

on("item_press", function(p)
	local idx0 = tonumber(arg(p, "i", 1))
	local px = tonumber(arg(p, "px", 2)) or 0
	local py = tonumber(arg(p, "py", 3)) or 0
	local alt = (tonumber(arg(p, "alt", 4)) or 0) > 0
	local shift = (tonumber(arg(p, "shift", 5)) or 0) > 0
	local ctrl = (tonumber(arg(p, "ctrl", 6)) or 0) > 0

	if is_drag_zoom_held(alt, shift, ctrl) then
		start_zoom_drag(px, py)
		return
	end
	if not idx0 then
		if canvas_locked then
			start_pan(px, py)
		end
		return
	end
	local idx = idx0 + 1
	local it = items[idx]
	if not it then
		return
	end

	if canvas_locked then
		-- While locked, clicking a video still selects it so its playback HUD
		-- appears, without moving, reordering, or allowing edits.
		if it.is_video then
			if selected_id ~= it.id or selected_count() ~= 1 then
				set_single_selection(it.id)
				publish_items()
			end
		else
			if selected_count() > 0 then
				clear_all_selection()
				publish_items()
			end
			start_pan(px, py)
		end
		return
	end

	local collapse_to_id: string? = nil
	local pre_drag_snap = capture_snapshot("Move")

	if shift or ctrl then
		if selected_ids[it.id] then
			selected_ids[it.id] = nil
			publish_items()
			return
		else
			selected_ids[it.id] = true
			publish_items()
		end
	elseif selected_ids[it.id] and selected_count() > 1 then
		-- Clicking an already-selected item in a multi-selection keeps the group
		-- intact for dragging; if released without moving, collapse to this item.
		collapse_to_id = it.id
	else
		-- Bring clicked item to front of z-order and select it.
		if idx < #items then
			table.remove(items, idx)
			table.insert(items, it)
		end
		set_single_selection(it.id)
		publish_items()
	end

	local origins: { DragItemOrigin } = {}
	for _, item in items do
		if selected_ids[item.id] then
			table.insert(origins, {
				id = item.id,
				start_x = item.x,
				start_y = item.y,
			})
		end
	end

	drag = {
		mode = "item",
		start_px = px,
		start_py = py,
		start_pan_x = camera.pan_x,
		start_pan_y = camera.pan_y,
		start_zoom = camera.zoom,
		drag_items = origins,
		collapse_to_id = collapse_to_id,
		undo_snap = pre_drag_snap,
		moved = false,
	}
	set_drag_mode("item")
end)

on("pointer_drag", function(p)
	local d = drag
	if not d then
		return
	end
	local px = tonumber(arg(p, "px", 1)) or d.start_px
	local py = tonumber(arg(p, "py", 2)) or d.start_py

	if d.mode == "pan" then
		camera.pan_x = d.start_pan_x + (px - d.start_px)
		camera.pan_y = d.start_pan_y + (py - d.start_py)
		d.moved = true
		publish_camera()
		schedule_save()
	elseif d.mode == "zooming" then
		-- Up or right zooms in; down or left zooms out, anchored at press point.
		local delta = (px - d.start_px) - (py - d.start_py)
		local target = clamp(d.start_zoom * math.pow(2, delta / 180), MIN_ZOOM, MAX_ZOOM)
		local ratio = target / d.start_zoom
		camera.pan_x = d.start_px - (d.start_px - d.start_pan_x) * ratio
		camera.pan_y = d.start_py - (d.start_py - d.start_pan_y) * ratio
		camera.zoom = target
		d.moved = true
		publish_camera()
		show_hud(format_zoom(camera.zoom))
		schedule_save()
	elseif d.mode == "item" and d.drag_items then
		local dx = (px - d.start_px) / camera.zoom
		local dy = (py - d.start_py) / camera.zoom
		if math.abs(px - d.start_px) > 1.5 or math.abs(py - d.start_py) > 1.5 then
			d.moved = true
		end
		if d.moved then
			local by_id: { [string]: DragItemOrigin } = {}
			for _, o in d.drag_items do
				by_id[o.id] = o
			end
			for _, it in items do
				local o = by_id[it.id]
				if o then
					it.x = o.start_x + dx
					it.y = o.start_y + dy
				end
			end
			publish_items()
			schedule_save()
		end
	elseif d.mode == "marquee" then
		local x0 = math.min(d.start_px, px)
		local y0 = math.min(d.start_py, py)
		local x1 = math.max(d.start_px, px)
		local y1 = math.max(d.start_py, py)
		fact.marquee_active = true
		fact.marquee_x = x0
		fact.marquee_y = y0
		fact.marquee_w = x1 - x0
		fact.marquee_h = y1 - y0
		d.moved = true

		local wx0, wy0 = screen_to_world(x0, y0)
		local wx1, wy1 = screen_to_world(x1, y1)
		local next_sel: { [string]: boolean } = {}
		if d.marquee_base then
			for id, v in d.marquee_base do
				if v then
					next_sel[id] = true
				end
			end
		end
		for _, it in items do
			if it.x + it.w >= wx0 and it.x <= wx1 and it.y + it.h >= wy0 and it.y <= wy1 then
				next_sel[it.id] = true
			end
		end
		selected_ids = next_sel
		publish_items()
	end
end)

local function finish_scrub()
	local sc = scrub
	if not sc then
		return
	end
	scrub = nil
	fact.vid_scrubbing = false
	local idx = find_item_index(sc.item_id)
	local it = if idx then items[idx] else nil
	if it and it.is_video then
		if sc.was_playing then
			start_video_play(it, it.pos or 0)
		elseif sc.moved then
			show_video_still(it, it.pos or 0)
		end
		sync_video_hud()
		schedule_save()
	end
end

local function cancel_film_drag()
	film_drag = nil
	fact.film_dragging = false
	fact.film_drag_over_canvas = false
	model.film_ghost = {}
end

local function end_drag()
	finish_scrub()
	cancel_film_drag()
	local d = drag
	drag = nil
	fact.marquee_active = false
	set_drag_mode("none")
	if d and d.mode == "item" and not d.moved and d.collapse_to_id then
		set_single_selection(d.collapse_to_id)
		publish_items()
		return
	end
	if d and d.moved and d.mode ~= "marquee" then
		if d.mode == "item" and d.undo_snap then
			push_undo(d.undo_snap)
		end
		write_board_now()
	end
end

on("pointer_release", end_drag)
on("window_blur", end_drag)

---------------------------------------------------------------------------
-- Video HUD controls (play/pause, frame stepping, timeline scrubbing)
---------------------------------------------------------------------------

local function toggle_selected_video_play()
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	if it.playing then
		local pos = current_video_pos(it)
		show_video_still(it, pos)
	else
		start_video_play(it, it.pos or 0)
	end
	sync_video_hud()
	write_board_now()
end

on("vid_toggle_play", toggle_selected_video_play)

on("vid_cycle_speed", function()
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	local cur_pos = current_video_pos(it)
	local cur_spd = it.speed or 1.0
	local next_spd = SPEED_STEPS[1]
	for i, s in SPEED_STEPS do
		if math.abs(cur_spd - s) < 0.02 then
			next_spd = SPEED_STEPS[(i % #SPEED_STEPS) + 1]
			break
		end
	end
	it.speed = next_spd
	if it.playing then
		start_video_play(it, cur_pos)
	end
	sync_video_hud()
	schedule_save()
end)

local function seek_selected_video(delta_sec: number)
	if delta_sec == 0 or scrub ~= nil then
		return
	end
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	local dur = it.duration or 0
	local cur = current_video_pos(it)
	local target = cur + delta_sec
	if dur > 0 then
		target = clamp(target, 0, max_video_pos(it))
	else
		target = math.max(0, target)
	end
	if it.playing then
		start_video_play(it, target)
	else
		show_video_still(it, target)
	end
	if frames_open then
		center_filmstrip_on(it, pos_to_frame(it, target))
	end
	sync_video_hud()
	schedule_save()
end

local function step_selected_video(dir: number)
	if dir == 0 then
		return
	end
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	local fps = it.fps or 30
	local dur = it.duration or 0
	local step = 1.0 / fps
	local cur = current_video_pos(it)
	local target = cur + dir * step
	if dur > 0 then
		if target < 0 then
			target = math.max(0, dur - step)
		elseif target >= dur - 0.25 * step then
			target = 0
		end
	else
		target = math.max(0, target)
	end
	show_video_still(it, target)
	if frames_open then
		keep_frame_in_view(it, pos_to_frame(it, target))
	end
	sync_video_hud()
	schedule_save()
end

on("vid_step", function(p)
	local dir = tonumber(arg(p, "dir", 1)) or 0
	step_selected_video(dir)
end)

on("vid_toggle_frames", function()
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		frames_open = false
		publish_filmstrip(false)
		return
	end
	frames_open = not frames_open
	if frames_open then
		film_item_id = it.id
		center_filmstrip_on(it, pos_to_frame(it, current_video_pos(it)))
		publish_filmstrip(true)
	else
		publish_filmstrip(false)
	end
end)

local function frame_stem(name: string): string
	local stem = string.match(name, "^(.*)%.[^%.]+$") or name
	if stem == "" then
		return "video"
	end
	return stem
end

local function pick_video_frame(it: BoardItem, frame_idx: number)
	local fps = it.fps or 30
	local total = video_total_frames(it)
	local f = clamp(math.floor(frame_idx + 0.5), 0, total - 1)
	local target = clamp(f / fps, 0, max_video_pos(it))
	show_video_still(it, target)
	sync_video_hud()
	schedule_save()
end

local function extract_frame_to_canvas(it: BoardItem, frame_idx: number, drop_sx: number, drop_sy: number)
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	if #items >= MAX_ITEMS then
		show_hud("Board is full (" .. MAX_ITEMS .. " items)")
		return
	end
	if work_dir == "" or it.abs == "" then
		return
	end
	local fps = it.fps or 30
	local total = video_total_frames(it)
	local f = clamp(math.floor(frame_idx + 0.5), 0, total - 1)
	local exact_sec = clamp(f / fps, 0, max_video_pos(it))
	local wx, wy = screen_to_world(drop_sx, drop_sy)
	local new_id = next_id()
	local rel = "images/" .. new_id .. ".png"
	local abs_dst = work_dir .. "/" .. rel
	local frame_name = string.format("%s_frame_%d.png", frame_stem(it.name), f + 1)

	run(
		"python3",
		{ VIDEO_FEEDER, "export", it.abs, string.format("%.6f", exact_sec), abs_dst },
		function(out, code)
			-- The board changed while the frame was decoded: it belongs to the
			-- old one, whose session may be gone.
			if work_dir .. "/" .. rel ~= abs_dst then
				return
			end
			if code == 0 and out and out ~= "" then
				local ok_j, res = pcall(json.decode, out)
				if ok_j and type(res) == "table" and res.ok == true then
					local iw = tonumber(res.w) or 0
					local ih = tonumber(res.h) or 0
					if iw > 0 and ih > 0 then
						if #items >= MAX_ITEMS then
							show_hud("Board is full (" .. MAX_ITEMS .. " items)")
							return
						end
						push_undo(capture_snapshot("Extract frame"))
						add_item({
							id = new_id,
							file = rel,
							abs = abs_dst,
							name = frame_name,
							x = wx - iw / 2,
							y = wy - ih / 2,
							w = iw,
							h = ih,
						}, "Added frame #" .. tostring(f + 1))
						return
					end
				end
			end
			show_hud("Could not extract frame")
		end
	)
end

on("film_thumb_press", function(p)
	local frame_idx = tonumber(arg(p, "frame", 1))
	local px = tonumber(arg(p, "px", 2)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 3)) or (view_h - 48)
	if frame_idx == nil then
		return
	end
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	local total = video_total_frames(it)
	local f = clamp(math.floor(frame_idx + 0.5), 0, total - 1)
	film_drag = {
		item_id = it.id,
		frame = f,
		start_px = px,
		start_py = py,
		dragging = false,
	}
end)

on("film_thumb_drag", function(p)
	local fd = film_drag
	if not fd then
		return
	end
	local w = tonumber(arg(p, "w", 3))
	local h = tonumber(arg(p, "h", 4))
	if w and w > 0 then
		view_w = w
	end
	if h and h > 0 then
		view_h = h
	end
	local px = tonumber(arg(p, "px", 1)) or fd.start_px
	local py = tonumber(arg(p, "py", 2)) or fd.start_py
	if not fd.dragging then
		local dx = px - fd.start_px
		local dy = py - fd.start_py
		if dx * dx + dy * dy < 36 and py >= view_h - 96 then
			return
		end
		fd.dragging = true
		local idx = find_item_index(fd.item_id)
		local it = if idx then items[idx] else nil
		local thumb_path = if it then film_thumbs.frame(it.abs, fd.frame) else nil
		text.film_drag_label = tostring(fd.frame + 1)
		model.film_ghost = {
			{
				pic = thumb_path or "",
				ready = (thumb_path ~= nil),
			},
		}
		fact.film_dragging = true
	end
	fact.film_drag_x = px
	fact.film_drag_y = py
	fact.film_drag_over_canvas = (py < view_h - 96)
end)

on("film_thumb_release", function(p)
	local fd = film_drag
	cancel_film_drag()
	if not fd then
		return
	end
	local w = tonumber(arg(p, "w", 3))
	local h = tonumber(arg(p, "h", 4))
	if w and w > 0 then
		view_w = w
	end
	if h and h > 0 then
		view_h = h
	end
	local px = tonumber(arg(p, "px", 1)) or fd.start_px
	local py = tonumber(arg(p, "py", 2)) or fd.start_py
	local idx = find_item_index(fd.item_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	if not fd.dragging then
		pick_video_frame(it, fd.frame)
		return
	end
	if py < view_h - 96 then
		extract_frame_to_canvas(it, fd.frame, px, py)
	end
end)

on("film_scroll", function(p)
	if not frames_open then
		return
	end
	local wy = tonumber(arg(p, "wy", 1)) or 0
	local wx = tonumber(arg(p, "wx", 2)) or 0
	local delta = if math.abs(wx) > 0.001 then -wx else -wy
	if math.abs(delta) < 0.001 then
		return
	end
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	film_scroll_px = clamp(film_scroll_px + delta * FILM_STEP * 1.4, 0, film_max_scroll(it))
	publish_filmstrip(true)
end)

on("film_bar_drag", function(p)
	if not frames_open then
		return
	end
	local ratio = clamp(tonumber(arg(p, "ratio", 1)) or 0, 0, 1)
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	film_scroll_px = ratio * film_max_scroll(it)
	publish_filmstrip(false)
	-- Debounce thumbnail extraction during rapid scrollbar drags so we only
	-- decode chunks where the user slows down or lands.
	film_drag_token += 1
	local token = film_drag_token
	after(FILM_DRAG_DEBOUNCE_MS, function()
		if token == film_drag_token and frames_open then
			publish_filmstrip(true)
		end
	end)
end)

on("vid_scrub_start", function(p)
	local ratio = clamp(tonumber(arg(p, "ratio", 1)) or 0, 0, 1)
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	local was_playing = (it.playing == true)
	local dur = it.duration or 0
	local target = if dur > 0 then clamp(ratio * dur, 0, max_video_pos(it)) else 0
	scrub = {
		item_id = it.id,
		was_playing = was_playing,
		moved = false,
		last_seek_at = os.clock(),
	}
	fact.vid_scrubbing = true
	stop_vid_ticker()
	show_video_still(it, target)
	fact.sel_playing = false
	fact.sel_progress = ratio
	text.sel_time_label = format_timecode(target)
	if frames_open then
		center_filmstrip_on(it, pos_to_frame(it, target))
		publish_filmstrip(true)
	end
end)

on("vid_scrub_move", function(p)
	local sc = scrub
	if not sc then
		return
	end
	local ratio = clamp(tonumber(arg(p, "ratio", 1)) or 0, 0, 1)
	local idx = find_item_index(sc.item_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	local dur = it.duration or 0
	local target = if dur > 0 then clamp(ratio * dur, 0, max_video_pos(it)) else 0
	sc.moved = true
	it.pos = target
	fact.sel_progress = ratio
	text.sel_time_label = format_timecode(target)
	if frames_open then
		center_filmstrip_on(it, pos_to_frame(it, target))
		publish_filmstrip(false)
	end
	local now = os.clock()
	if now - sc.last_seek_at >= SCRUB_THROTTLE_S then
		sc.last_seek_at = now
		show_video_still(it, target)
	end
end)

on("vid_scrub_end", finish_scrub)

local function is_over_filmstrip(px: number, py: number): boolean
	if not frames_open then
		return false
	end
	local x1 = math.max(view_w - 10, 210)
	local y0 = view_h - 96
	local y1 = view_h - 10
	if px >= 10 and px <= x1 and py >= y0 and py <= y1 then
		return true
	end
	if mouse.over and mouse.x and mouse.y then
		if mouse.x >= 10 and mouse.x <= x1 and mouse.y >= y0 and mouse.y <= y1 then
			return true
		end
	end
	return false
end

on("canvas_scroll", function(p)
	if file_loading then
		return
	end
	local w = tonumber(arg(p, "w", 5))
	local h = tonumber(arg(p, "h", 6))
	if w and w > 0 then
		view_w = w
	end
	if h and h > 0 then
		view_h = h
	end
	local wy = tonumber(arg(p, "wy", 1)) or 0
	local wx = tonumber(arg(p, "wx", 2)) or 0
	local px = tonumber(arg(p, "px", 3)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 4)) or (view_h / 2)
	local mods = tonumber(arg(p, "mods", 7)) or 0
	local alt = (mods % 2) >= 1
	local shift = (math.floor(mods / 2) % 2) >= 1
	local ctrl = (math.floor(mods / 4) % 2) >= 1
	if wy == 0 and wx == 0 then
		return
	end
	-- Don't zoom or pan the canvas when scrolling inside the open frame timeline.
	if is_over_filmstrip(px, py) then
		return
	end
	local wants_zoom = (global_scroll_zoom_mod == "none")
		or (global_scroll_zoom_mod == "ctrl" and ctrl)
		or (global_scroll_zoom_mod == "alt" and alt)
		or (global_scroll_zoom_mod == "shift" and shift)
	if wants_zoom then
		if wy ~= 0 then
			zoom_at(camera.zoom * math.pow(1.12, wy), px, py)
		end
	else
		local pan_step = 48
		if shift and global_scroll_zoom_mod ~= "shift" and wx == 0 and wy ~= 0 then
			camera.pan_x += wy * pan_step
		else
			camera.pan_x += wx * pan_step
			camera.pan_y += wy * pan_step
		end
		publish_camera()
		schedule_save(false)
	end
end)

on("canvas_pinch", function(p)
	if file_loading then
		return
	end
	local w = tonumber(arg(p, "w", 4))
	local h = tonumber(arg(p, "h", 5))
	if w and w > 0 then
		view_w = w
	end
	if h and h > 0 then
		view_h = h
	end
	local scale = tonumber(arg(p, "s", 1)) or 1
	local px = tonumber(arg(p, "px", 2)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 3)) or (view_h / 2)
	if scale <= 0 or math.abs(scale - 1) < 1e-5 then
		return
	end
	if is_over_filmstrip(px, py) then
		return
	end
	zoom_at(camera.zoom * scale, px, py)
end)

---------------------------------------------------------------------------
-- Drag-and-drop from external applications
---------------------------------------------------------------------------

local function handle_drop(data: any, _mime: any)
	if type(data) ~= "string" or data == "" then
		return
	end
	local paths: { string } = {}
	for line in string.gmatch(data, "[^\r\n]+") do
		local s = trim(line)
		if s ~= "" and string.sub(s, 1, 1) ~= "#" then
			table.insert(paths, s)
		end
	end
	if #paths == 0 then
		return
	end
	-- Dropping a .pin board file opens it in this window.
	if #paths == 1 and string.match(string.lower(paths[1]), "%.pin$") then
		open_pin_file(paths[1])
		return
	end
	if file_loading then
		return
	end
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	local sx, sy = placement_screen_point()
	import_paths(paths, sx, sy)
end

on("drop:canvas", handle_drop)
on("drop:drop_overlay", handle_drop)

---------------------------------------------------------------------------
-- Commands & lifecycle
---------------------------------------------------------------------------

on("paste_cmd", function(p)
	local w = tonumber(arg(p, "w", 1)) or view_w
	local h = tonumber(arg(p, "h", 2)) or view_h
	paste_from_clipboard(w, h)
end)

on("copy_selected", copy_selected)

local function select_all_items()
	if #items == 0 then
		return
	end
	selected_ids = {}
	for _, it in items do
		selected_ids[it.id] = true
	end
	publish_items()
	if #items == 1 then
		show_hud("Selected 1 item")
	else
		show_hud("Selected " .. #items .. " items")
	end
end

on("select_all", select_all_items)

on("delete_selected", delete_selected)
on("undo_cmd", undo_last)
on("redo_cmd", redo_last)

on("align_selected", function(p)
	local dir = tonumber(arg(p, "dir", 1))
	if dir ~= nil then
		align_selected(dir)
	end
end)

on("clear_selection", function()
	if drag and drag.middle then
		finish_middle_pan()
		return
	end
	if selected_count() > 0 then
		clear_all_selection()
		publish_items()
	end
end)

on("reset_view", function(p)
	local w = tonumber(arg(p, "w", 1)) or view_w
	local h = tonumber(arg(p, "h", 2)) or view_h
	reset_view(w, h)
end)

on("fit_view", function(p)
	local w = tonumber(arg(p, "w", 1)) or view_w
	local h = tonumber(arg(p, "h", 2)) or view_h
	fit_view(w, h)
end)

on("view_sized", function(p)
	local w = tonumber(arg(p, "w", 1))
	local h = tonumber(arg(p, "h", 2))
	if w and w > 0 then
		view_w = w
	end
	if h and h > 0 then
		view_h = h
	end
	if frames_open then
		publish_filmstrip(true)
	end
end)

---------------------------------------------------------------------------
-- Context menu
---------------------------------------------------------------------------

on("open_menu", function(p)
	if file_loading then
		return
	end
	local px = tonumber(arg(p, "px", 1)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 2)) or (view_h / 2)
	local item_i = tonumber(arg(p, "item_i", 3))
	if item_i ~= nil and item_i >= 0 then
		local it = items[item_i + 1]
		if it and not selected_ids[it.id] then
			set_single_selection(it.id)
			publish_items()
		end
	end
	local sel_n = selected_count()
	local clip_rows = (if sel_n > 0 then 1 else 0)
		+ (if sel_n >= 2 and not canvas_locked then 1 else 0)
		+ (if not canvas_locked then 1 else 0)
	local ctx_h = MENU_H + (if clip_rows > 0 then (clip_rows * 34 + 9) else 0)
	local max_x = math.max(MENU_MARGIN, view_w - MENU_W - MENU_MARGIN)
	local max_y = math.max(MENU_MARGIN, view_h - ctx_h - MENU_MARGIN)
	fact.menu_x = clamp(px, MENU_MARGIN, max_x)
	fact.menu_y = clamp(py, MENU_MARGIN, max_y)
	fact.menu_page = "ctx"
	fact.menu_open = true
end)

local function open_new_window()
	run("sh", { NEW_WINDOW_SCRIPT }, nil, { output = false })
end

on("menu_new", open_new_window)

local function open_file_dialog()
	local ok, picked = pcall(sys.ask, "files.pick", "open", "*.pin")
	if not ok then
		log("pinboard: files.pick open failed:", picked)
		show_hud("File picker unavailable")
		return
	end
	if type(picked) == "string" and picked ~= "" then
		open_pin_file(picked)
	end
end

on("menu_open_file", open_file_dialog)

on("menu_open_recents", function()
	recents.refresh()
end)

on("open_recent", function(p)
	local idx = tonumber(arg(p, "idx", 1))
	local path = if idx then recents.path(idx) else nil
	if path then
		open_pin_file(path)
	end
end)

on("clear_recents", function()
	recents.clear()
	show_hud("Cleared recent boards")
end)

local function prompt_save_as()
	local default_name = "board.pin"
	if current_file and current_file ~= "" then
		default_name = string.match(current_file, "([^/]+)$") or default_name
	end
	local ok, picked = pcall(sys.ask, "files.pick", "save", default_name)
	if not ok then
		log("pinboard: files.pick save failed:", picked)
		show_hud("File picker unavailable")
		return
	end
	if type(picked) == "string" and picked ~= "" then
		save_to_pin(picked)
	end
end

local function save_current_or_prompt()
	if current_file and current_file ~= "" then
		save_to_pin(current_file)
	else
		prompt_save_as()
	end
end

on("menu_save", save_current_or_prompt)

on("menu_save_as", prompt_save_as)

local function toggle_canvas_lock()
	canvas_locked = not canvas_locked
	fact.canvas_locked = canvas_locked
	if canvas_locked then
		local idx = find_item_index(selected_id)
		local sel = if idx then items[idx] else nil
		if selected_count() > 0 and (selected_count() > 1 or not sel or not sel.is_video) then
			clear_all_selection()
			publish_items()
		end
		if drag and (drag.mode == "item" or drag.mode == "marquee") then
			drag = nil
			fact.marquee_active = false
			set_drag_mode("none")
		end
	else
		show_hud("Canvas unlocked")
	end
	write_board_now()
end

on("menu_toggle_lock", toggle_canvas_lock)

on("set_appearance", function(p)
	local idx = tonumber(arg(p, "mode", 1))
	local mode = if idx ~= nil then APPEARANCE_NAMES[idx] else nil
	if not mode then
		return
	end
	global_appearance = mode
	-- Clear any per-board override so changing the global setting applies live.
	local had_override = board_appearance_override ~= nil
	board_appearance_override = nil
	publish_appearance()
	write_settings_now()
	if had_override then
		write_board_now()
	end
end)

on("toggle_grid", function()
	global_show_grid = not effective_show_grid()
	local had_override = board_grid_override ~= nil
	board_grid_override = nil
	publish_appearance()
	write_settings_now()
	if had_override then
		write_board_now()
	end
end)

---------------------------------------------------------------------------
-- Keybindings & Canvas/Mouse preferences
---------------------------------------------------------------------------

local MODIFIER_KEY_NAMES: { [string]: boolean } = {
	Control_L = true,
	Control_R = true,
	Shift_L = true,
	Shift_R = true,
	Alt_L = true,
	Alt_R = true,
	Super_L = true,
	Super_R = true,
	Meta_L = true,
	Meta_R = true,
	ISO_Level3_Shift = true,
	Caps_Lock = true,
	Num_Lock = true,
	Scroll_Lock = true,
}

local SHIFTED_KEY_MAP: { [string]: string } = {
	less = "comma",
	greater = "period",
	exclam = "1",
	at = "2",
	numbersign = "3",
	dollar = "4",
	percent = "5",
	asciicircum = "6",
	ampersand = "7",
	asterisk = "8",
	parenleft = "9",
	parenright = "0",
	underscore = "minus",
	plus = "equal",
	braceleft = "bracketleft",
	braceright = "bracketright",
	bar = "backslash",
	colon = "semicolon",
	quotedbl = "apostrophe",
	question = "slash",
	asciitilde = "grave",
}

local PRETTY_KEY_NAMES: { [string]: string } = {
	left = "←",
	right = "→",
	up = "↑",
	down = "↓",
	backspace = "Backspace",
	delete = "Del",
	["return"] = "Enter",
	kp_enter = "Enter",
	insert = "Ins",
	comma = ",",
	period = ".",
	minus = "-",
	equal = "=",
	slash = "/",
	backslash = "\\",
	bracketleft = "[",
	bracketright = "]",
	semicolon = ";",
	apostrophe = "'",
	grave = "`",
	space = "Space",
	page_up = "PgUp",
	page_down = "PgDn",
	home = "Home",
	["end"] = "End",
	tab = "Tab",
	iso_left_tab = "Tab",
}

local PRETTY_MOD_NAMES: { [string]: string } = {
	ctrl = "Ctrl",
	alt = "Alt",
	shift = "Shift",
	super = "Super",
}

local function normalize_key_name(raw: string): string
	local low = string.lower(raw)
	if SHIFTED_KEY_MAP[low] then
		return SHIFTED_KEY_MAP[low]
	end
	if low == "iso_left_tab" then
		return "tab"
	end
	return low
end

local function build_combo(ctrl: boolean, alt: boolean, shift: boolean, super: boolean, key_name: string): string
	local parts: { string } = {}
	if ctrl then
		table.insert(parts, "ctrl")
	end
	if alt then
		table.insert(parts, "alt")
	end
	if shift then
		table.insert(parts, "shift")
	end
	if super then
		table.insert(parts, "super")
	end
	table.insert(parts, key_name)
	return table.concat(parts, "+")
end

local function format_combo(combo: string?, empty_fallback: string): string
	if not combo or combo == "" then
		return empty_fallback
	end
	local out: { string } = {}
	for tok in string.gmatch(combo, "[^+]+") do
		if PRETTY_MOD_NAMES[tok] then
			table.insert(out, PRETTY_MOD_NAMES[tok])
		elseif PRETTY_KEY_NAMES[tok] then
			table.insert(out, PRETTY_KEY_NAMES[tok])
		elseif string.match(tok, "^f%d+$") or #tok == 1 then
			table.insert(out, string.upper(tok))
		else
			table.insert(out, string.upper(string.sub(tok, 1, 1)) .. string.sub(tok, 2))
		end
	end
	return table.concat(out, "+")
end

local function first_combo_for(action_id: string): string
	local idx = KB_INDEX_BY_ID[action_id]
	if not idx then
		return ""
	end
	local pair = keybindings[idx]
	if pair[1] and pair[1] ~= "" then
		return pair[1]
	end
	if pair[2] and pair[2] ~= "" then
		return pair[2]
	end
	return ""
end

local function mod_label(m: string): string
	if m == "ctrl" then
		return "Ctrl"
	elseif m == "alt" then
		return "Alt"
	elseif m == "shift" then
		return "Shift"
	end
	return ""
end

publish_keybindings = function()
	-- Rebuild reverse lookup map (combo -> action_id)
	combo_to_action = {}
	local mod_count = 0
	if global_canvas_drag ~= "pan" then
		mod_count += 1
	end
	if global_drag_zoom_mod ~= "alt" then
		mod_count += 1
	end
	if global_scroll_zoom_mod ~= "none" then
		mod_count += 1
	end

	local rows = {}
	local cur_section = ""
	for i, def in KB_ACTIONS do
		if def.section ~= cur_section then
			cur_section = def.section
			table.insert(rows, {
				key = "hdr_" .. cur_section,
				action = -1,
				label = cur_section,
				is_header = true,
				pri = "",
				sec = "",
				pri_empty = true,
				sec_empty = true,
				pri_cap = false,
				sec_cap = false,
				modified = false,
			})
		end
		local pair = keybindings[i]
		local p1 = pair[1] or ""
		local p2 = pair[2] or ""
		if p1 ~= "" then
			combo_to_action[p1] = def.id
		end
		if p2 ~= "" then
			combo_to_action[p2] = def.id
		end
		local is_mod = (p1 ~= def.defaults[1]) or (p2 ~= def.defaults[2])
		if is_mod then
			mod_count += 1
		end
		local cap_pri = (kb_capture ~= nil and kb_capture.action_idx == i and kb_capture.slot == 1)
		local cap_sec = (kb_capture ~= nil and kb_capture.action_idx == i and kb_capture.slot == 2)
		table.insert(rows, {
			key = "act_" .. def.id,
			action = i,
			label = def.label,
			is_header = false,
			pri = format_combo(p1, "—"),
			sec = format_combo(p2, "—"),
			pri_empty = (p1 == ""),
			sec_empty = (p2 == ""),
			pri_cap = cap_pri,
			sec_cap = cap_sec,
			modified = is_mod,
		})
		if def.hint_text then
			text[def.hint_text] = format_combo(if p1 ~= "" then p1 else p2, "")
		end
	end

	fact.canvas_drag = global_canvas_drag
	fact.drag_zoom_mod = global_drag_zoom_mod
	fact.scroll_zoom_mod = global_scroll_zoom_mod
	fact.kb_capturing = (kb_capture ~= nil)
	fact.kb_modified_count = mod_count

	if mod_count == 0 then
		text.kb_summary = "Default"
	elseif mod_count == 1 then
		text.kb_summary = "1 customized"
	else
		text.kb_summary = tostring(mod_count) .. " customized"
	end

	-- Keep empty-canvas hint lines in sync with current bindings
	local paste_lbl = format_combo(first_combo_for("edit_paste"), "")
	if paste_lbl ~= "" then
		text.empty_title = "Paste with " .. paste_lbl .. " or drop images or videos here"
	else
		text.empty_title = "Drop images or videos here"
	end

	local hint_parts: { string } = {}
	if global_canvas_drag == "pan" then
		table.insert(hint_parts, "Drag or Space+drag to pan")
	else
		table.insert(hint_parts, "Middle-drag or Space+drag to pan")
	end
	local scroll_lbl = if global_scroll_zoom_mod == "none"
		then "Scroll"
		else (mod_label(global_scroll_zoom_mod) .. "+scroll")
	if global_drag_zoom_mod ~= "off" then
		table.insert(hint_parts, scroll_lbl .. " or " .. mod_label(global_drag_zoom_mod) .. "+drag to zoom")
	else
		table.insert(hint_parts, scroll_lbl .. " to zoom")
	end
	local reset_lbl = format_combo(first_combo_for("view_reset"), "")
	if reset_lbl ~= "" then
		table.insert(hint_parts, reset_lbl .. " to reset")
	end
	text.empty_hint = table.concat(hint_parts, " · ")

	-- The list mixes 26 px section headers with 38 px rows, so pleamar's
	-- windowed-list guess (every row as tall as the first) cuts it short:
	-- give it its real length (`content: kb_content_h` in scene/menu.plm).
	local content_h = 0
	for _, row in rows do
		content_h += if row.is_header then 26 else 38
	end
	fact.kb_content_h = content_h + 6 * math.max(#rows - 1, 0)
	model.kb_rows = rows
end

local function dispatch_action(action_id: string)
	if action_id == "file_new" then
		open_new_window()
	elseif action_id == "file_open" then
		open_file_dialog()
	elseif action_id == "file_save" then
		save_current_or_prompt()
	elseif action_id == "file_save_as" then
		prompt_save_as()
	elseif action_id == "file_quit" then
		fact.req_quit = true
	elseif action_id == "edit_copy" then
		copy_selected()
	elseif action_id == "edit_paste" then
		paste_from_clipboard(view_w, view_h)
	elseif action_id == "edit_select_all" then
		select_all_items()
	elseif action_id == "edit_delete" then
		delete_selected()
	elseif action_id == "edit_undo" then
		undo_last()
	elseif action_id == "edit_redo" then
		redo_last()
	elseif action_id == "view_reset" then
		reset_view(view_w, view_h)
	elseif action_id == "view_fit" then
		fit_view(view_w, view_h)
	elseif action_id == "view_fullscreen" then
		req_fullscreen_seq += 1
		fact.req_fullscreen = req_fullscreen_seq
	elseif action_id == "view_lock" then
		toggle_canvas_lock()
	elseif action_id == "vid_play_pause" then
		toggle_selected_video_play()
	elseif action_id == "vid_skip_back" then
		seek_selected_video(-VIDEO_SKIP_S)
	elseif action_id == "vid_skip_fwd" then
		seek_selected_video(VIDEO_SKIP_S)
	elseif action_id == "vid_prev_frame" then
		step_selected_video(-1)
	elseif action_id == "vid_next_frame" then
		step_selected_video(1)
	elseif action_id == "align_left" then
		align_selected(0)
	elseif action_id == "align_right" then
		align_selected(1)
	elseif action_id == "align_top" then
		align_selected(2)
	elseif action_id == "align_bottom" then
		align_selected(3)
	end
end

on("key_down", function(raw_name)
	if type(raw_name) ~= "string" or raw_name == "" then
		return
	end
	if MODIFIER_KEY_NAMES[raw_name] then
		return
	end
	local ctrl = held("Control_L") or held("Control_R")
	local alt = held("Alt_L") or held("Alt_R")
	local shift = held("Shift_L") or held("Shift_R")
	local super = held("Super_L") or held("Super_R")

	local key_norm = normalize_key_name(raw_name)
	if key_norm == "escape" then
		if kb_capture ~= nil then
			kb_capture = nil
			publish_keybindings()
		end
		return
	end

	local combo = build_combo(ctrl, alt, shift, super, key_norm)

	if kb_capture ~= nil then
		if combo == "space" then
			show_hud("Space is reserved")
			return
		end
		local cap = kb_capture
		local stolen_from: string? = nil
		for i, def in KB_ACTIONS do
			local pair = keybindings[i]
			for s = 1, 2 do
				if pair[s] == combo and not (i == cap.action_idx and s == cap.slot) then
					pair[s] = ""
					if i ~= cap.action_idx then
						stolen_from = def.label
					end
				end
			end
		end
		keybindings[cap.action_idx][cap.slot] = combo
		kb_capture = nil
		publish_keybindings()
		write_settings_now()
		if stolen_from then
			show_hud("Unbound from " .. stolen_from)
		end
		return
	end

	if file_loading then
		local action_id = combo_to_action[combo]
		if action_id == "file_quit" or action_id == "view_fullscreen" then
			dispatch_action(action_id)
		end
		return
	end

	if fact.menu_open then
		return
	end

	local action_id = combo_to_action[combo]
	if action_id then
		dispatch_action(action_id)
	end
end)

on("set_canvas_drag", function(p)
	local idx = tonumber(arg(p, "mode", 1))
	local mode = if idx ~= nil then CANVAS_DRAG_NAMES[idx] else nil
	if not mode or mode == global_canvas_drag then
		return
	end
	global_canvas_drag = mode
	publish_keybindings()
	write_settings_now()
end)

on("set_drag_zoom_mod", function(p)
	local idx = tonumber(arg(p, "mode", 1))
	local mode = if idx ~= nil then DRAG_ZOOM_MOD_NAMES[idx] else nil
	if not mode or mode == global_drag_zoom_mod then
		return
	end
	global_drag_zoom_mod = mode
	publish_keybindings()
	write_settings_now()
end)

on("set_scroll_zoom_mod", function(p)
	local idx = tonumber(arg(p, "mode", 1))
	local mode = if idx ~= nil then SCROLL_ZOOM_MOD_NAMES[idx] else nil
	if not mode or mode == global_scroll_zoom_mod then
		return
	end
	global_scroll_zoom_mod = mode
	publish_keybindings()
	write_settings_now()
end)

on("kb_start_capture", function(p)
	local idx = tonumber(arg(p, "idx", 1))
	local slot0 = tonumber(arg(p, "slot", 2))
	if not idx or not keybindings[idx] or (slot0 ~= 0 and slot0 ~= 1) then
		return
	end
	local slot = slot0 + 1
	if kb_capture and kb_capture.action_idx == idx and kb_capture.slot == slot then
		kb_capture = nil
	else
		kb_capture = { action_idx = idx, slot = slot }
	end
	publish_keybindings()
end)

on("kb_clear_slot", function(p)
	local idx = tonumber(arg(p, "idx", 1))
	local slot0 = tonumber(arg(p, "slot", 2))
	if not idx or not keybindings[idx] or (slot0 ~= 0 and slot0 ~= 1) then
		return
	end
	local slot = slot0 + 1
	if kb_capture and kb_capture.action_idx == idx and kb_capture.slot == slot then
		kb_capture = nil
	end
	if keybindings[idx][slot] ~= "" then
		keybindings[idx][slot] = ""
		publish_keybindings()
		write_settings_now()
	else
		publish_keybindings()
	end
end)

on("kb_reset_action", function(p)
	local idx = tonumber(arg(p, "idx", 1))
	if not idx or not KB_ACTIONS[idx] then
		return
	end
	local def = KB_ACTIONS[idx]
	-- Steal defaults back if another action currently occupies them.
	for _, default_combo in def.defaults do
		if default_combo ~= "" then
			for j, other_pair in keybindings do
				if j ~= idx then
					if other_pair[1] == default_combo then
						other_pair[1] = ""
					end
					if other_pair[2] == default_combo then
						other_pair[2] = ""
					end
				end
			end
		end
	end
	keybindings[idx] = { def.defaults[1], def.defaults[2] }
	if kb_capture and kb_capture.action_idx == idx then
		kb_capture = nil
	end
	publish_keybindings()
	write_settings_now()
end)

on("kb_reset_all", function()
	global_canvas_drag = "pan"
	global_drag_zoom_mod = "alt"
	global_scroll_zoom_mod = "none"
	for i, def in KB_ACTIONS do
		keybindings[i] = { def.defaults[1], def.defaults[2] }
	end
	kb_capture = nil
	publish_keybindings()
	write_settings_now()
	show_hud("Keybindings reset to defaults")
end)

on("kb_cancel_capture", function()
	if kb_capture ~= nil then
		kb_capture = nil
		publish_keybindings()
	end
end)

publish_keybindings()
load_board()
