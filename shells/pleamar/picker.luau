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

-- Where each monitor is on the desktop, from saturnctl's Outputs, to read
-- one pixel there with grim (`color.sh point`). Asked each time picking
-- starts: monitors come and go.
local places: { [string]: { number } } = {}
-- One reading at a time, always of the newest place; at least this long
-- between two.
local GAP_MS = 40
local busy = false
local wanted: { number }? = nil
local last_sent = -1
local read_next: () -> ()

local function load_places()
	run("saturnctl", { "outputs" }, function(out, code)
		if code ~= 0 or type(out) ~= "string" then
			return
		end
		local ok, list = pcall(json.decode, out)
		if not ok or type(list) ~= "table" then
			return
		end
		local by_name = {}
		for _, o in list do
			if type(o.name) == "string" and tonumber(o.x) and tonumber(o.y) then
				by_name[o.name] = { tonumber(o.x) :: number, tonumber(o.y) :: number }
			end
		end
		places = by_name
		read_next()
	end)
end

function read_next()
	if busy or not wanted or not fact.picking then
		return
	end
	local w = wanted :: { number }
	local name = text["screen." .. w[1] .. ".name"]
	local at = name and places[name]
	if not at then
		return -- kept until the places arrive (load_places)
	end
	wanted = nil
	busy = true
	local gx, gy = string.format("%d", at[1] + w[2]), string.format("%d", at[2] + w[3])
	run("sh", { "scripts/color.sh", "point", gx, gy }, function(out, code)
		local r, g, b = string.match(out or "", "(%d+)%D+(%d+)%D+(%d+)")
		if code == 0 and r and fact.picking then
			local rgb = (tonumber(r) :: number) * 65536 + (tonumber(g) :: number) * 256 + (tonumber(b) :: number)
			if rgb ~= last_sent then
				last_sent = rgb
				tell_shell("emit color_hover " .. string.format("%d", rgb))
			end
		end
		after(GAP_MS, function()
			busy = false
			read_next()
		end)
	end)
end

on("hover", function(p)
	wanted = { arg(p, "s", 1), arg(p, "x", 2), arg(p, "y", 3) }
	read_next()
end)

on("fact:picking", function(picking)
	if picking then
		last_sent = -1
		load_places()
	else
		wanted = nil
	end
end)

load_places()
