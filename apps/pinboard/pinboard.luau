--!strict
-- Pinboard's logic: infinite canvas camera, clipboard & drag-and-drop image
-- import, selection/z-order/dragging/deletion, and debounced autosave to
-- ~/.local/share/pinboard/autosave/ (board.json + images/).

local HELPER = "scripts/board.py"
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

type BoardItem = {
	id: string,
	file: string, -- relative path inside board folder: "images/<id>.<ext>"
	abs: string, -- resolved absolute path for Pleamar's image loader
	name: string,
	x: number,
	y: number,
	w: number,
	h: number,
}

type DragState = {
	mode: "pan" | "item" | "zooming",
	start_px: number,
	start_py: number,
	start_pan_x: number,
	start_pan_y: number,
	start_zoom: number,
	item_id: string?,
	start_ix: number?,
	start_iy: number?,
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
local selected_id: string? = nil
local canvas_locked = false
local global_appearance: AppearanceMode = "matte"
local global_show_grid = true
local board_appearance_override: AppearanceMode? = nil
local board_grid_override: boolean? = nil
local drag: DragState? = nil
local id_seq = 0
local board_loaded = false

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

local function publish_items()
	local rows = {}
	for _, it in items do
		table.insert(rows, {
			key = it.id,
			name = it.name,
			pic = it.abs,
			x = it.x,
			y = it.y,
			w = it.w,
			h = it.h,
			selected = (selected_id == it.id),
		})
	end
	model.items = rows
end

local function set_drag_mode(mode: "none" | "pan" | "item" | "zooming")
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
		table.insert(serialized_items, {
			id = it.id,
			file = it.file,
			name = it.name,
			x = it.x,
			y = it.y,
			w = it.w,
			h = it.h,
		})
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
	selected_id = nil
	drag = nil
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
						table.insert(loaded, {
							id = raw.id,
							file = raw.file,
							abs = raw.abs,
							name = if type(raw.name) == "string" and raw.name ~= "" then raw.name else raw.id,
							x = tonumber(raw.x) or 0,
							y = tonumber(raw.y) or 0,
							w = w,
							h = h,
						})
					end
				end
			end
		end
		items = loaded
	end

	fact.canvas_locked = canvas_locked
	publish_appearance()
	publish_camera()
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
		show_hud("Board is full (" .. MAX_ITEMS .. " images)")
		return
	end
	table.insert(items, item)
	selected_id = item.id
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
						add_item({
							id = id,
							file = res.rel,
							abs = res.abs,
							name = if type(res.name) == "string" and res.name ~= "" then res.name else id,
							x = base_wx - w / 2 + offset,
							y = base_wy - h / 2 + offset,
							w = w,
							h = h,
						}, nil)
					end
				end
			end
			if pending == 0 then
				if added == 1 then
					show_hud("Added image")
				elseif added > 1 then
					show_hud("Added " .. added .. " images")
				else
					show_hud("No supported image found")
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
				for idx, raw in res.items do
					local iw = tonumber(raw.w) or 0
					local ih = tonumber(raw.h) or 0
					if iw > 0 and ih > 0 and type(raw.rel) == "string" and type(raw.abs) == "string" then
						local offset = (idx - 1) * CASCADE_WORLD
						added += 1
						add_item({
							id = if type(raw.id) == "string" then raw.id else next_id(),
							file = raw.rel,
							abs = raw.abs,
							name = if type(raw.name) == "string" and raw.name ~= "" then raw.name else base_id,
							x = base_wx - iw / 2 + offset,
							y = base_wy - ih / 2 + offset,
							w = iw,
							h = ih,
						}, nil)
					end
				end
				if added == 1 then
					show_hud("Pasted image")
					return
				elseif added > 1 then
					show_hud("Pasted " .. added .. " images")
					return
				end
			elseif ok_j and type(res) == "table" and res.reason and res.reason ~= "no_wl_paste" then
				log("pinboard: wl-paste:", res.reason, res.detail or "")
			end
		end
		paste_fallback_pleamar(sx, sy)
	end)
end

local function delete_selected()
	if canvas_locked then
		show_hud("Canvas is locked")
		return
	end
	local idx = find_item_index(selected_id)
	if not idx then
		return
	end
	local removed = table.remove(items, idx)
	selected_id = nil
	if drag and drag.mode == "item" and removed and drag.item_id == removed.id then
		drag = nil
		set_drag_mode("none")
	end
	publish_items()
	write_board_now()
	if removed then
		run("python3", helper_args("delete-file", removed.file), nil, { output = false })
	end
	show_hud("Deleted")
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

on("canvas_press", function(p)
	local px = tonumber(arg(p, "px", 1)) or 0
	local py = tonumber(arg(p, "py", 2)) or 0
	local ctrl = (tonumber(arg(p, "ctrl", 3)) or 0) > 0

	if ctrl then
		start_zoom_drag(px, py)
		return
	end
	if selected_id ~= nil then
		selected_id = nil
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
	local ctrl = (tonumber(arg(p, "ctrl", 4)) or 0) > 0

	if ctrl then
		start_zoom_drag(px, py)
		return
	end
	if canvas_locked then
		start_pan(px, py)
		return
	end
	if not idx0 then
		return
	end
	local idx = idx0 + 1
	local it = items[idx]
	if not it then
		return
	end

	-- Bring clicked item to front of z-order and select it.
	if idx < #items then
		table.remove(items, idx)
		table.insert(items, it)
	end
	selected_id = it.id
	publish_items()

	drag = {
		mode = "item",
		start_px = px,
		start_py = py,
		start_pan_x = camera.pan_x,
		start_pan_y = camera.pan_y,
		start_zoom = camera.zoom,
		item_id = it.id,
		start_ix = it.x,
		start_iy = it.y,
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
	elseif d.mode == "item" and d.item_id and d.start_ix and d.start_iy then
		local idx = find_item_index(d.item_id)
		if idx then
			local it = items[idx]
			it.x = d.start_ix + (px - d.start_px) / camera.zoom
			it.y = d.start_iy + (py - d.start_py) / camera.zoom
			d.moved = true
			publish_items()
			schedule_save()
		end
	end
end)

local function end_drag()
	local d = drag
	drag = nil
	set_drag_mode("none")
	if d and d.moved then
		write_board_now()
	end
end

on("pointer_release", end_drag)
on("window_blur", end_drag)

on("canvas_scroll", function(p)
	local wy = tonumber(arg(p, "wy", 1)) or 0
	local px = tonumber(arg(p, "px", 3)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 4)) or (view_h / 2)
	if wy == 0 then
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

on("delete_selected", delete_selected)

on("clear_selection", function()
	if selected_id ~= nil then
		selected_id = nil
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
end)

---------------------------------------------------------------------------
-- Context menu
---------------------------------------------------------------------------

on("open_menu", function(p)
	local px = tonumber(arg(p, "px", 1)) or (view_w / 2)
	local py = tonumber(arg(p, "py", 2)) or (view_h / 2)
	local max_x = math.max(MENU_MARGIN, view_w - MENU_W - MENU_MARGIN)
	local max_y = math.max(MENU_MARGIN, view_h - MENU_H - MENU_MARGIN)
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
		if selected_id ~= nil then
			selected_id = nil
			publish_items()
		end
		if drag and drag.mode == "item" then
			drag = nil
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
