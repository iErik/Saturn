--!strict
-- Recently opened .pin boards list, required by pinboard.luau.
--
-- Stored in $XDG_DATA_HOME/pinboard/recents.json (managed atomically by
-- scripts/board.py so multiple Pinboard windows never clobber each other or
-- settings.json).

type RecentEntry = {
	path: string,
	name: string,
	dir: string,
}

local MAX_RECENTS = 20
local ROW_H = 46
local ROW_GAP = 4

return function(helper: string, get_current_file: () -> string?)
	local entries: { RecentEntry } = {}
	local recents = {}

	local function publish()
		local cur = get_current_file()
		local rows = {}
		for i, entry in entries do
			table.insert(rows, {
				key = entry.path,
				idx = i,
				name = entry.name,
				dir = entry.dir,
				is_current = (cur ~= nil and cur ~= "" and entry.path == cur),
			})
		end
		local n = #rows
		fact.recents_count = n
		fact.recents_content_h = if n > 0 then (n * ROW_H + math.max(n - 1, 0) * ROW_GAP) else 0
		model.recent_files = rows
	end

	function recents.apply(raw_list: any)
		local next_entries: { RecentEntry } = {}
		if type(raw_list) == "table" then
			for _, raw in raw_list do
				if #next_entries >= MAX_RECENTS then
					break
				end
				if type(raw) == "table" and type(raw.path) == "string" and raw.path ~= "" then
					local name = if type(raw.name) == "string" and raw.name ~= ""
						then raw.name
						else (string.match(raw.path, "([^/]+)$") or raw.path)
					local dir = if type(raw.dir) == "string" then raw.dir else ""
					table.insert(next_entries, {
						path = raw.path,
						name = name,
						dir = dir,
					})
				end
			end
		end
		entries = next_entries
		publish()
	end

	function recents.refresh()
		run("python3", { helper, "recents" }, function(out, code)
			if code ~= 0 or not out or out == "" then
				return
			end
			local ok, res = pcall(json.decode, out)
			if ok and type(res) == "table" and res.ok == true then
				recents.apply(res.items)
			end
		end)
	end

	function recents.path(idx: number): string?
		local entry = entries[idx]
		return if entry then entry.path else nil
	end

	function recents.clear()
		entries = {}
		publish()
		run("python3", { helper, "recents-clear" }, nil, { output = false })
	end

	return recents
end
