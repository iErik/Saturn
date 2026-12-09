--!strict
-- Pinboard's logic: infinite canvas camera, clipboard & drag-and-drop image
-- import, selection/z-order/dragging/deletion, and debounced autosave to
-- ~/.local/share/pinboard/autosave/ (board.json + images/).

local HELPER = "scripts/board.py"
local VIDEO_FEEDER = "scripts/video_feed.py"
local NEW_WINDOW_SCRIPT = "scripts/new-window.sh"
local MAX_ITEMS = 128
local MIN_ZOOM = 0.05
local MAX_ZOOM = 16.0
local SAVE_DEBOUNCE_MS = 350
local HUD_MS = 1400
local CASCADE_WORLD = 28
local MENU_W = 196
local MENU_H = 123
local MENU_MARGIN = 10
local VIDEO_MAX_H = 1080
local SCRUB_THROTTLE_S = 0.07
local SPEED_STEPS = { 1.0, 0.5, 0.25, 2.0 }
local FILM_CARD_W = 92
local FILM_GAP = 6
local FILM_STEP = FILM_CARD_W + FILM_GAP
local FILM_MAX_SLOTS = 32
local THUMB_CHUNK = 32
local FILM_DRAG_DEBOUNCE_MS = 90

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
	moved: boolean,
}

local work_dir = ""
local is_autosave = true
local current_file: string? = nil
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
local canvas_locked = false
local global_appearance: AppearanceMode = "matte"
local global_show_grid = true
local board_appearance_override: AppearanceMode? = nil
local board_grid_override: boolean? = nil
local drag: DragState? = nil
local scrub: ScrubState? = nil
local id_seq = 0
local board_gen = 0
local board_loaded = false
local vid_ticker: any = nil
local frames_open = false
local film_item_id: string? = nil
local film_scroll_px = 0
local film_last_active_frame = -1
local film_drag_token = 0
local film_thumbs: { [string]: { [number]: string } } = {}
local film_inflight: { [string]: boolean } = {}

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

local function format_speed(spd: number): string
	if math.abs(spd - 1.0) < 0.01 then
		return "x1"
	elseif math.abs(spd - 2.0) < 0.01 then
		return "x2"
	elseif math.abs(spd - 0.5) < 0.01 then
		return "x0.5"
	end
	return "x0.25"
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
	local cache = film_thumbs[abs_path]
	if not cache then
		cache = {}
		film_thumbs[abs_path] = cache
	end
	local chunk_end = math.min(total - 1, chunk_start + THUMB_CHUNK - 1)
	local any_missing = false
	for f = chunk_start, chunk_end do
		if cache[f] == nil then
			any_missing = true
			break
		end
	end
	if not any_missing then
		return
	end
	local inflight_key = abs_path .. ":" .. tostring(chunk_start)
	if film_inflight[inflight_key] then
		return
	end
	film_inflight[inflight_key] = true

	local fps = it.fps or 30
	run(
		"python3",
		{
			VIDEO_FEEDER,
			"thumbs",
			abs_path,
			tostring(chunk_start),
			tostring(THUMB_CHUNK),
			string.format("%.4f", fps),
			tostring(total),
		},
		function(out, code)
			film_inflight[inflight_key] = nil
			if code ~= 0 or not out or out == "" then
				return
			end
			local ok, res = pcall(json.decode, out)
			if not ok or type(res) ~= "table" or res.ok ~= true or type(res.files) ~= "table" then
				return
			end
			local c = film_thumbs[abs_path]
			if not c then
				c = {}
				film_thumbs[abs_path] = c
			end
			local added = false
			for k, path in res.files do
				local fn = tonumber(k)
				if fn ~= nil and type(path) == "string" and path ~= "" then
					c[fn] = path
					added = true
				end
			end
			if added and frames_open then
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
	local cache = film_thumbs[it.abs] or {}

	local rows = {}
	for f = first_frame, last_frame do
		local thumb_path = cache[f]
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

local function open_video_stream(it: BoardItem, spawn_args: { string })
	if not it.is_video then
		return
	end
	local seq = (it.stream_seq or 0) + 1
	it.stream_seq = seq
	local next_name = make_stream_name(it.id, seq)

	-- First load: bind immediately so the scene paints frames as soon as they arrive.
	if not it.stream_name then
		it.stream_name = next_name
		it.pending_stream = nil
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
	open_video_stream(it, {
		"python3",
		VIDEO_FEEDER,
		"play",
		it.abs,
		string.format("%.6f", start_pos),
		tostring(VIDEO_MAX_H),
		string.format("%g", spd),
	})
end

local function show_video_still(it: BoardItem, at_pos: number)
	if not it.is_video then
		return
	end
	local dur = it.duration or 0
	local pos = if dur > 0 then clamp(at_pos, 0, max_video_pos(it)) else math.max(0, at_pos)
	it.playing = false
	it.pos = pos
	it.started_at = nil
	open_video_stream(it, {
		"python3",
		VIDEO_FEEDER,
		"still",
		it.abs,
		string.format("%.6f", pos),
		tostring(VIDEO_MAX_H),
	})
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
	local encoded = json.encode({
		version = 1,
		appearance = global_appearance,
		show_grid = global_show_grid,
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
	board_gen += 1
	clear_all_selection()
	drag = nil
	scrub = nil
	fact.marquee_active = false
	frames_open = false
	film_item_id = nil
	film_scroll_px = 0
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

local function load_board()
	run("python3", { HELPER, "init" }, function(out, code)
		board_loaded = true
		if code ~= 0 or not out or out == "" then
			publish_appearance()
			publish_camera()
			publish_items()
			update_doc_title()
			return
		end
		local ok, data = pcall(json.decode, out)
		if not ok or type(data) ~= "table" then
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
		dirty = false
		local settings = data.settings
		if type(settings) == "table" then
			if type(settings.appearance) == "string" and VALID_APPEARANCE[settings.appearance] then
				global_appearance = settings.appearance :: AppearanceMode
			end
			if type(settings.show_grid) == "boolean" then
				global_show_grid = settings.show_grid
			end
		end
		apply_board_state(data.board)
		if type(data.open_error) == "string" and data.open_error ~= "" then
			log("pinboard: failed to open .pin on startup:", data.open_error)
			show_hud("Could not open board")
		end
	end)
end

local function open_pin_file(path: string)
	if trim(path) == "" then
		return
	end
	run("python3", { HELPER, "unpack", path }, function(out, code)
		if code ~= 0 or not out or out == "" then
			show_hud("Could not open board")
			return
		end
		local ok, res = pcall(json.decode, out)
		if not ok or type(res) ~= "table" or res.ok ~= true or type(res.dir) ~= "string" then
			log("pinboard: unpack failed:", if ok and type(res) == "table" then res.error else out)
			show_hud("Invalid .pin file")
			return
		end
		work_dir = res.dir
		is_autosave = false
		current_file = if type(res.current_file) == "string" then res.current_file else path
		dirty = false
		apply_board_state(res.board)
		local name = if type(res.name) == "string" and res.name ~= "" then res.name else "board.pin"
		show_hud("Opened " .. name)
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
	run("python3", helper_args("pack", dest_path), function(out, code)
		save_in_flight = false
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
		current_file = res.path
		dirty = false
		update_doc_title()
		local name = if type(res.name) == "string" and res.name ~= "" then res.name else "board.pin"
		show_hud("Saved " .. name)

		-- Detach from autosave/ once saved to an explicit .pin file so future
		-- edits or deletes in this document never mutate the scratchpad.
		if was_autosave then
			is_autosave = false
			run("python3", helper_args("clone-session"), function(cout, ccode)
				if ccode == 0 and cout and cout ~= "" then
					local cok, cres = pcall(json.decode, cout)
					if cok and type(cres) == "table" and cres.ok == true and type(cres.dir) == "string" then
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
	local pending = #paths
	local added = 0
	local added_videos = 0

	for idx, raw_path in paths do
		local id = next_id()
		local offset = (idx - 1) * CASCADE_WORLD
		run("python3", helper_args("import-file", raw_path, id), function(out, code)
			pending -= 1
			if code == 0 and out and out ~= "" then
				local ok, res = pcall(json.decode, out)
				if ok and type(res) == "table" and res.ok == true then
					local w = tonumber(res.w) or 0
					local h = tonumber(res.h) or 0
					if w > 0 and h > 0 then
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
			if pending == 0 then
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
	run("python3", helper_args("paste-clipboard", base_id), function(out, code)
		if code == 0 and out and out ~= "" then
			local ok_j, res = pcall(json.decode, out)
			if ok_j and type(res) == "table" and res.ok == true and type(res.items) == "table" then
				local added = 0
				local added_videos = 0
				for idx, raw in res.items do
					local iw = tonumber(raw.w) or 0
					local ih = tonumber(raw.h) or 0
					if iw > 0 and ih > 0 and type(raw.rel) == "string" and type(raw.abs) == "string" then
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
	items = kept
	clear_all_selection()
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
	for _, removed in removed_list do
		run("python3", helper_args("delete-file", removed.file), nil, { output = false })
	end
	if #removed_list == 1 then
		show_hud("Deleted")
	else
		show_hud("Deleted " .. #removed_list .. " items")
	end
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

on("canvas_press", function(p)
	local px = tonumber(arg(p, "px", 1)) or 0
	local py = tonumber(arg(p, "py", 2)) or 0
	local alt = (tonumber(arg(p, "alt", 3)) or 0) > 0
	local shift = (tonumber(arg(p, "shift", 4)) or 0) > 0
	local ctrl = (tonumber(arg(p, "ctrl", 5)) or 0) > 0

	if alt then
		start_zoom_drag(px, py)
		return
	end
	if (shift or ctrl) and not canvas_locked then
		start_marquee(px, py, shift or ctrl)
		return
	end
	if selected_count() > 0 then
		clear_all_selection()
		publish_items()
	end
	start_pan(px, py)
end)

on("pan_press", function(p)
	local px = tonumber(arg(p, "px", 1)) or 0
	local py = tonumber(arg(p, "py", 2)) or 0
	start_pan(px, py)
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

	if alt then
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

local function end_drag()
	finish_scrub()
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
		write_board_now()
	end
end

on("pointer_release", end_drag)
on("window_blur", end_drag)

---------------------------------------------------------------------------
-- Video HUD controls (play/pause, frame stepping, timeline scrubbing)
---------------------------------------------------------------------------

on("vid_toggle_play", function()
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
end)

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

on("vid_step", function(p)
	local dir = tonumber(arg(p, "dir", 1)) or 0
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

on("film_pick", function(p)
	local frame_idx = tonumber(arg(p, "frame", 1))
	if frame_idx == nil then
		return
	end
	local idx = find_item_index(selected_id)
	local it = if idx then items[idx] else nil
	if not it or not it.is_video then
		return
	end
	local fps = it.fps or 30
	local total = video_total_frames(it)
	local f = clamp(math.floor(frame_idx + 0.5), 0, total - 1)
	local target = clamp(f / fps, 0, max_video_pos(it))
	show_video_still(it, target)
	sync_video_hud()
	schedule_save()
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

on("canvas_scroll", function(p)
	local wy = tonumber(arg(p, "wy", 1)) or 0
	local px = tonumber(arg(p, "px", 3)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 4)) or (view_h / 2)
	if wy == 0 then
		return
	end
	-- Don't zoom the canvas when scrolling inside the open frame timeline.
	if frames_open and px >= 10 and px <= view_w - 10 and py >= view_h - 96 and py <= view_h - 10 then
		return
	end
	zoom_at(camera.zoom * math.pow(1.12, wy), px, py)
end)

on("canvas_pinch", function(p)
	local scale = tonumber(arg(p, "s", 1)) or 1
	local px = tonumber(arg(p, "px", 2)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 3)) or (view_h / 2)
	if scale <= 0 or math.abs(scale - 1) < 1e-5 then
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

on("select_all", function()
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
end)

on("delete_selected", delete_selected)

on("clear_selection", function()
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
	local clip_rows = (if selected_count() > 0 then 1 else 0) + (if not canvas_locked then 1 else 0)
	local ctx_h = MENU_H + (if clip_rows > 0 then (clip_rows * 34 + 9) else 0)
	local max_x = math.max(MENU_MARGIN, view_w - MENU_W - MENU_MARGIN)
	local max_y = math.max(MENU_MARGIN, view_h - ctx_h - MENU_MARGIN)
	fact.menu_x = clamp(px, MENU_MARGIN, max_x)
	fact.menu_y = clamp(py, MENU_MARGIN, max_y)
	fact.menu_page = "ctx"
	fact.menu_open = true
end)

on("menu_new", function()
	run("sh", { NEW_WINDOW_SCRIPT }, nil, { output = false })
end)

on("menu_open_file", function()
	local ok, picked = pcall(sys.ask, "files.pick", "open", "*.pin")
	if not ok then
		log("pinboard: files.pick open failed:", picked)
		show_hud("File picker unavailable")
		return
	end
	if type(picked) == "string" and picked ~= "" then
		open_pin_file(picked)
	end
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

on("menu_save", function()
	if current_file and current_file ~= "" then
		save_to_pin(current_file)
	else
		prompt_save_as()
	end
end)

on("menu_save_as", prompt_save_as)

on("menu_toggle_lock", function()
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
end)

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

load_board()
