-- The colour picker's cover (picker.plm): reads the pixel clicked and tells
-- the Shell (saturn.luau) with `pleamar --say saturn`, as one number,
-- red × 65536 + green × 256 + blue (`--say` carries one). Escape tells it
-- `color_cancel`.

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
