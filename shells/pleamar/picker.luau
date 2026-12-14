-- The colour picker's cover (picker.plm): reads the pixel clicked and tells
-- the Shell (saturn.luau) with `pleamar --say saturn`, as one number,
-- red × 65536 + green × 256 + blue (`--say` carries one). Escape tells it
-- `color_cancel`. While picking, it also reads the pixel under the pointer
-- as it moves and sends it as `color_hover`, so the Shell's floor shows the
-- colour live.

-- How long the cover takes to go before the screen is read, so it is not
-- in the screenshot.
local COVER_GONE_MS = 120

local function arg(payload: any, name: string, position: number): any
	if type(payload) == "table" then
		local v = payload[name]
		if v == nil then
			v = payload[position]
		end
		return v
	end
	return payload
end

local function tell_shell(what: string)
	run("pleamar", { "--say", "saturn", what }, nil, { output = false })
end

on("pick_at", function(p)
	local scr, x, y, w = arg(p, "s", 1), arg(p, "x", 2), arg(p, "y", 3), arg(p, "w", 4)
	local name = text["screen." .. scr .. ".name"]
	if not name or name == "" then
		tell_shell("emit color_cancel")
		return
	end
	after(COVER_GONE_MS, function()
		local args = { "scripts/color.sh", "pixel", name, string.format("%d", x), string.format("%d", y), string.format("%d", w or 0) }
		run("sh", args, function(out, code)
			local r, g, b = string.match(out or "", "(%d+)%D+(%d+)%D+(%d+)")
			if code ~= 0 or not r then
				log("colour picker: could not read the pixel", code, out)
				tell_shell("emit color_cancel")
				return
			end
			local rgb = (tonumber(r) :: number) * 65536 + (tonumber(g) :: number) * 256 + (tonumber(b) :: number)
			tell_shell("emit color_picked " .. string.format("%d", rgb))
		end)
	end)
end)

on("cancelled", function()
	tell_shell("emit color_cancel")
end)

---------------------------------------------------------------------------
-- Live: the colour under the pointer
---------------------------------------------------------------------------

-- Snapshot each Output cleanly before raising `mag_ready`: reading with
-- `grim` while the overlay magnifier is visible captures the magnifier itself.
-- Logical widths come from saturnctl's Outputs so HiDPI monitors map logical
-- pointer coordinates to physical PPM pixels.
local widths: { [string]: number } = {}
-- One reading at a time, always of the newest place; at least this long
-- between two.
local GAP_MS = 10
local SNAP_TIMEOUT_MS = 500
local session = 0
local snap_id = 0
local snap_ready = false
local busy = false
local wanted: { number }? = nil
local last_hover: { number }? = nil
local last_sent = -1
local read_next: () -> ()

local function clean_snap(id: number)
	if id > 0 then
		run("sh", { "scripts/color.sh", "clean", string.format("%d", id) }, nil, { output = false })
	end
end

local function screen_names(): { string }
	local list = {}
	for i = 0, 15 do
		local name = text["screen." .. i .. ".name"]
		if not name or name == "" then
			break
		end
		table.insert(list, name)
	end
	return list
end

local function begin_snap(sid: number, names: { string })
	if session ~= sid or not fact.picking then
		return
	end
	if #names == 0 then
		fact.mag_ready = true
		return
	end
	local args = { "scripts/color.sh", "snap", string.format("%d", sid) }
	for _, n in names do
		table.insert(args, n)
	end
	run("sh", args, function(_, code)
		if session ~= sid or not fact.picking then
			clean_snap(sid)
			return
		end
		if code == 0 then
			snap_id = sid
			snap_ready = true
		end
		fact.mag_ready = true
		read_next()
	end)
end

local function start_session()
	session += 1
	local sid = session
	clean_snap(snap_id)
	snap_id = 0
	snap_ready = false
	fact.mag_ready = false
	last_hover = nil
	last_sent = -1
	busy = false

	-- Never leave the magnifier hidden if saturnctl or grim stalls.
	after(SNAP_TIMEOUT_MS, function()
		if session == sid and fact.picking and not fact.mag_ready then
			fact.mag_ready = true
		end
	end)

	run("saturnctl", { "outputs" }, function(out, code)
		if session ~= sid or not fact.picking then
			return
		end
		local names: { string } = {}
		if code == 0 and type(out) == "string" then
			local ok, list = pcall(json.decode, out)
			if ok and type(list) == "table" then
				local by_name = {}
				for _, o in list do
					if type(o.name) == "string" and o.name ~= "" then
						table.insert(names, o.name)
						if tonumber(o.width) then
							by_name[o.name] = tonumber(o.width) :: number
						end
					end
				end
				widths = by_name
			end
		end
		if #names == 0 then
			names = screen_names()
		end
		begin_snap(sid, names)
	end)
end

function read_next()
	if busy or not wanted or not fact.picking or not snap_ready then
		return
	end
	local w = wanted :: { number }
	local name = text["screen." .. w[1] .. ".name"]
	if not name or name == "" then
		return
	end
	local sw = widths[name] or 0
	wanted = nil
	busy = true
	local sid = snap_id
	local args = {
		"scripts/color.sh",
		"read",
		string.format("%d", sid),
		name,
		string.format("%d", w[2]),
		string.format("%d", w[3]),
		string.format("%d", sw),
	}
	run("sh", args, function(out, code)
		local function done()
			after(GAP_MS, function()
				if session == sid then
					busy = false
					read_next()
				end
			end)
		end
		local r, g, b = string.match(out or "", "(%d+)%D+(%d+)%D+(%d+)")
		if code == 0 and r and fact.picking and snap_id == sid then
			local rgb = (tonumber(r) :: number) * 65536 + (tonumber(g) :: number) * 256 + (tonumber(b) :: number)
			if rgb ~= last_sent then
				last_sent = rgb
				-- Wait for `--say` to finish before the next read so two
				-- `color_hover` updates cannot race and arrive out of order.
				run("pleamar", { "--say", "saturn", "emit color_hover " .. string.format("%d", rgb) }, function()
					done()
				end, { output = false })
				return
			end
		end
		done()
	end)
end

on("hover", function(p)
	local s, x, y = arg(p, "s", 1), arg(p, "x", 2), arg(p, "y", 3)
	if fact.picking and last_hover and last_hover[1] == s and last_hover[2] == x and last_hover[3] == y then
		return
	end
	if fact.picking then
		last_hover = { s, x, y }
	end
	wanted = { s, x, y }
	read_next()
end)

on("fact:picking", function(picking)
	if picking then
		start_session()
	else
		session += 1
		fact.mag_ready = false
		snap_ready = false
		last_hover = nil
		wanted = nil
		clean_snap(snap_id)
		snap_id = 0
	end
end)

-- Sweep any snapshot left behind by a previous process.
run("sh", { "scripts/color.sh", "clean" }, nil, { output = false })
