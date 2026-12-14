-- Saturn Settings' Keybindings page, required by settings.luau, which hands it
-- what it shares (`shared`) and is given back `load` (on opening the page).
--
-- The Compositor's key bindings come from saturnctl (`binds.list`, through
-- the backend's `binds-list`): the user's, from their config, and Saturn's,
-- from Saturn's own file, which `binds.set` writes whole. Saturn never removes
-- a key of the user's config: a key recorded over one of them is added beside
-- it, and the old one stays bound (said in the row) until the user removes it.
-- The page groups the bindings into rows, one per action (two slots each, as
-- Pinboard's), under groups: Saturn's own shortcuts first, then the
-- Compositor's by category.

return function(shared)
	local arg = shared.arg
	local trim = shared.trim
	local show_hud = shared.show_hud
	local BACKEND = shared.backend

	-- Saturn's shortcuts: the numbers saturn.luau's `shortcut` knows. Change
	-- neither without the other.
	local SATURN_SHORTCUTS = {
		{ n = 1, title = "Launcher" },
		{ n = 2, title = "Launcher: Emoji" },
		{ n = 3, title = "Launcher: Clipboard" },
		{ n = 4, title = "Control Center" },
		{ n = 5, title = "Toolbar" },
		{ n = 6, title = "Notification Center" },
		{ n = 7, title = "Screenshot" },
		{ n = 8, title = "Colour Picker" },
		{ n = 9, title = "Pinboard" },
		{ n = 10, title = "Saturn Settings" },
		{ n = 11, title = "Pin or Unpin the Pill" },
	}

	local GROUPS = {
		{ key = "saturn", label = "Saturn" },
		{ key = "apps", label = "Applications" },
		{ key = "media", label = "Media" },
		{ key = "windows", label = "Windows" },
		{ key = "workspaces", label = "Workspaces" },
		{ key = "monitors", label = "Monitors" },
		{ key = "screenshots", label = "Screenshots" },
		{ key = "system", label = "System" },
	}

	local MAX_ROWS = 64
	local MAX_CAPS = 5
	local REPLACED_FILE = "keyboard.json"

	type Entry = { keys: string, source: string, active: boolean }
	type Row = {
		id: string,
		n: number, -- a Saturn shortcut's number; 0 for the Compositor's
		title: string,
		bind_title: string, -- the config's own title, written along with Saturn's copies
		category: string,
		action: string,
		options: string,
		entries: { Entry },
		-- What the page shows, worked out by `layout_row`.
		slots: { Entry? },
		sub: string,
		warn: boolean,
	}

	local list: any = nil -- the last Binds object
	local shortcut_cmd: { string } = { "saturn-shortcut" }
	local specs: { any } = {} -- Saturn's file, as Bind_Specs
	local rows: { Row } = {}
	local shown: { Row } = {} -- the rows on the page, in order
	local group_sel = 1
	-- Keys of the user's that a recording replaced in a full row: shown in its
	-- note, not in a slot (lower-case keys → true).
	local replaced: { [string]: boolean } = {}
	local capture: { row: Row, slot: number }? = nil
	local pending: string? = nil -- keys waiting for Enter to take them over
	local busy = false

	local ok_r, saved = pcall(sys.ask, "files.read", REPLACED_FILE, "json")
	if ok_r and type(saved) == "table" and type(saved.replaced) == "table" then
		for _, k in saved.replaced do
			if type(k) == "string" then
				replaced[string.lower(k)] = true
			end
		end
	end

	local function save_replaced()
		local out = {}
		for k in replaced do
			table.insert(out, k)
		end
		table.sort(out)
		pcall(sys.call, "files.write", REPLACED_FILE, { replaced = out })
	end

	---------------------------------------------------------------------------
	-- Keys: Bind's form ("Super+Shift+Q") and how they are shown
	---------------------------------------------------------------------------

	local MOD_ORDER = { "Super", "Ctrl", "Alt", "Shift", "ISO_Level3_Shift", "ISO_Level5_Shift" }
	local MOD_ALIASES: { [string]: string } = {
		super = "Super", win = "Super", logo = "Super", meta = "Super",
		ctrl = "Ctrl", control = "Ctrl",
		alt = "Alt",
		shift = "Shift",
		iso_level3_shift = "ISO_Level3_Shift", altgr = "ISO_Level3_Shift", mod5 = "ISO_Level3_Shift",
		iso_level5_shift = "ISO_Level5_Shift", mod3 = "ISO_Level5_Shift",
	}

	-- A shifted symbol is bound by its key: Shift+1, not Shift+exclam.
	local UNSHIFTED: { [string]: string } = {
		exclam = "1", at = "2", numbersign = "3", dollar = "4", percent = "5",
		asciicircum = "6", ampersand = "7", asterisk = "8", parenleft = "9",
		parenright = "0", underscore = "minus", plus = "equal", braceleft = "bracketleft",
		braceright = "bracketright", bar = "backslash", colon = "semicolon",
		quotedbl = "apostrophe", less = "comma", greater = "period", question = "slash",
		asciitilde = "grave", iso_left_tab = "Tab",
	}

	local PRETTY: { [string]: string } = {
		["return"] = "Enter", kp_enter = "Enter", space = "Space", tab = "Tab",
		backspace = "Backspace", delete = "Del", insert = "Ins", escape = "Esc",
		left = "←", right = "→", up = "↑", down = "↓",
		page_up = "PgUp", page_down = "PgDn", prior = "PgUp", next = "PgDn",
		home = "Home", ["end"] = "End", print = "Print",
		comma = ",", period = ".", minus = "-", equal = "=", slash = "/",
		backslash = "\\", bracketleft = "[", bracketright = "]", semicolon = ";",
		apostrophe = "'", grave = "`",
		wheelscrollup = "Scroll ↑", wheelscrolldown = "Scroll ↓",
		wheelscrollleft = "Scroll ←", wheelscrollright = "Scroll →",
		mouseleft = "Left Click", mouseright = "Right Click", mousemiddle = "Middle Click",
		mouseback = "Mouse Back", mouseforward = "Mouse Forward",
		xf86audioraisevolume = "Volume Up", xf86audiolowervolume = "Volume Down",
		xf86audiomute = "Mute", xf86audiomicmute = "Mic Mute", xf86audioplay = "Play",
		xf86audiopause = "Pause", xf86audionext = "Next", xf86audioprev = "Previous",
		xf86audiostop = "Stop", xf86monbrightnessup = "Brightness Up",
		xf86monbrightnessdown = "Brightness Down",
		iso_level3_shift = "AltGr", iso_level5_shift = "Level5",
	}

	local function key_caps(keys: string): { string }
		local caps = {}
		for part in string.gmatch(keys, "[^+]+") do
			local low = string.lower(part)
			local label = PRETTY[low]
			if not label and string.sub(low, 1, 4) == "xf86" then
				label = string.sub(part, 5)
			end
			if not label and string.sub(low, 1, 3) == "kp_" then
				label = "Num " .. string.sub(part, 4)
			end
			table.insert(caps, label or (if #part == 1 then string.upper(part) else part))
		end
		return caps
	end

	local function pretty(keys: string): string
		return table.concat(key_caps(keys), "+")
	end

	local function join_keys(mods: { [string]: boolean }, key: string): string
		local parts = {}
		for _, m in MOD_ORDER do
			if mods[m] then
				table.insert(parts, m)
			end
		end
		if #key == 1 then
			key = string.upper(key)
		end
		table.insert(parts, key)
		return table.concat(parts, "+")
	end

	local function same(a: string, b: string): boolean
		return string.lower(a) == string.lower(b)
	end

	-- Keys that may be bound alone, without Super, Ctrl or Alt.
	local function binds_alone(key: string): boolean
		local low = string.lower(key)
		return string.match(low, "^f%d+$") ~= nil
			or string.sub(low, 1, 4) == "xf86"
			or low == "print" or low == "pause" or low == "scroll_lock"
			or low == "menu" or low == "insert" or low == "help"
	end

	-- The keys typed into the field while recording: "super+shift+q",
	-- "Mod+T" (Mod is what the Compositor says it is).
	local function parse_typed(s: string): string?
		local mods: { [string]: boolean } = {}
		local parts = {}
		for p in string.gmatch(s, "[^+]+") do
			table.insert(parts, trim(p))
		end
		if #parts == 0 then
			return nil
		end
		for i = 1, #parts - 1 do
			local low = string.lower(parts[i])
			local m = if low == "mod" then (list and list.mod_key or "Super") else MOD_ALIASES[low]
			if not m then
				return nil
			end
			mods[m] = true
		end
		local key = parts[#parts]
		if key == "" or string.match(key, "^[%w_]+$") == nil then
			return nil
		end
		return join_keys(mods, UNSHIFTED[string.lower(key)] or key)
	end

	---------------------------------------------------------------------------
	-- Rows
	---------------------------------------------------------------------------

	-- The Saturn shortcut a command runs, if it is one of ours.
	local function shortcut_of(cmd: any): number?
		if type(cmd) ~= "table" or #cmd == 0 then
			return nil
		end
		local first = string.match(cmd[1], "[^/]+$") or ""
		if first == "saturn-shortcut" then
			return tonumber(cmd[2])
		end
		if first == "pleamar" then
			return tonumber(string.match(cmd[#cmd], "^emit shortcut (%d+)$") or "")
		end
		return nil
	end

	local function shortcut_command(n: number): { string }
		local cmd = table.clone(shortcut_cmd)
		if string.match(cmd[1], "[^/]+$") == "saturn-shortcut" then
			table.insert(cmd, tostring(n))
		else
			table.insert(cmd, "emit shortcut " .. n)
		end
		return cmd
	end

	local function row_of_keys(keys: string): Row?
		for _, r in rows do
			for _, e in r.entries do
				if same(e.keys, keys) and (e.source == "saturn" or e.active) then
					return r
				end
			end
		end
		return nil
	end

	-- Which keys go in the two slots, and what the row says under its title.
	local function layout_row(r: Row)
		local sats, users, hidden = {}, {}, {}
		for _, e in r.entries do
			if e.source == "saturn" then
				table.insert(sats, e)
			elseif replaced[string.lower(e.keys)] and #r.entries > 2 then
				table.insert(hidden, e)
			else
				table.insert(users, e)
			end
		end
		local slots = {}
		if #users + #sats <= 2 then
			for _, e in users do
				table.insert(slots, e)
			end
			for _, e in sats do
				table.insert(slots, e)
			end
		else
			-- Full: Saturn's keys first, the user's in what is left.
			for _, e in sats do
				if #slots < 2 then
					table.insert(slots, e)
				end
			end
			for _, e in users do
				if #slots < 2 then
					table.insert(slots, e)
				else
					table.insert(hidden, e)
				end
			end
		end
		r.slots = { slots[1], slots[2] }

		local notes, warn = {}, false
		local config = if list then (string.match(list.main_config or "", "[^/]+$") or "your config") else "your config"
		for _, e in hidden do
			table.insert(notes, pretty(e.keys) .. " is still bound in " .. config)
			warn = true
		end
		for _, e in r.entries do
			if e.source == "user" and not e.active then
				local owner = nil
				for _, o in rows do
					if o ~= r then
						for _, oe in o.entries do
							if oe.source == "saturn" and oe.active and same(oe.keys, e.keys) then
								owner = o
							end
						end
					end
				end
				if owner then
					table.insert(notes, pretty(e.keys) .. " is taken by " .. owner.title)
					warn = true
				end
			end
		end
		if #notes == 0 and r.n == 0 and #sats > 0 then
			table.insert(notes, "Changed in Saturn")
		end
		r.sub = table.concat(notes, " · ")
		r.warn = warn
	end

	local function rebuild()
		rows = {}
		local by_action: { [string]: Row } = {}
		for _, s in SATURN_SHORTCUTS do
			local r: Row = {
				id = "s" .. s.n, n = s.n, title = s.title, bind_title = s.title, category = "saturn",
				action = "", options = "", entries = {}, slots = {}, sub = "", warn = false,
			}
			table.insert(rows, r)
		end
		specs = {}
		for _, b in (if list then list.binds else {}) do
			local entry: Entry = { keys = b.keys, source = b.source, active = b.active == true }
			if b.source == "saturn" then
				local spec: any = { keys = b.keys, title = b.title }
				local n = shortcut_of(b.command)
				if n then
					spec.command = b.command
				else
					spec.action = b.action
					spec.options = b.options
				end
				table.insert(specs, spec)
				if n and rows[n] then
					table.insert(rows[n].entries, entry)
					continue
				end
			end
			local id = b.action .. "\n" .. b.options
			local r = by_action[id]
			if not r then
				r = {
					id = id, n = 0, title = b.name, bind_title = b.title, category = b.category,
					action = b.action, options = b.options, entries = {}, slots = {}, sub = "", warn = false,
				}
				by_action[id] = r
				table.insert(rows, r)
			end
			-- The user's own name for it wins over one Saturn wrote.
			if b.source == "user" and r.entries[1] and r.entries[1].source == "saturn" then
				r.title = b.name
				r.bind_title = b.title
			end
			table.insert(r.entries, entry)
		end
		for _, r in rows do
			layout_row(r)
		end
	end

	local function matches(r: Row, q: string): boolean
		if string.find(string.lower(r.title), q, 1, true) then
			return true
		end
		for _, e in r.entries do
			if string.find(string.lower(e.keys), q, 1, true) or string.find(string.lower(pretty(e.keys)), q, 1, true) then
				return true
			end
		end
		return false
	end

	local function slot_state(r: Row, i: number): number
		if capture and capture.row == r and capture.slot == i then
			return 5
		end
		local e = r.slots[i]
		if not e then
			return 0
		end
		if e.source == "saturn" then
			return if e.active then 3 else 4
		end
		return if e.active then 1 else 2
	end

	local function caps_list(e: Entry?): { any }
		local out = {}
		if e then
			for i, c in key_caps(e.keys) do
				if i > MAX_CAPS then
					break
				end
				table.insert(out, { t = c })
			end
		end
		return out
	end

	local function publish()
		local q = string.lower(trim(text.kb_q or ""))
		local counts: { [string]: number } = {}
		for _, r in rows do
			if q == "" or matches(r, q) then
				counts[r.category] = (counts[r.category] or 0) + 1
			end
		end
		local groups = {}
		for i, g in GROUPS do
			if g.key == "saturn" or (counts[g.key] or 0) > 0 then
				table.insert(groups, { key = g.key, label = g.label, n = counts[g.key] or 0, sel = q == "" and i == group_sel, gi = i })
			end
		end
		model.kb_groups = groups
		fact.kb_groups_n = #groups
		fact.kb_searching = q ~= ""

		shown = {}
		local cat = GROUPS[group_sel].key
		for _, r in rows do
			if #shown >= MAX_ROWS then
				break
			end
			if (q == "" and r.category == cat) or (q ~= "" and matches(r, q)) then
				table.insert(shown, r)
			end
		end
		text.kb_group_title = if q == "" then GROUPS[group_sel].label else string.format("Results (%d)", #shown)

		local out = {}
		for i, r in shown do
			local has_saturn = false
			for _, e in r.entries do
				if e.source == "saturn" then
					has_saturn = true
				end
			end
			table.insert(out, {
				key = r.id, idx = i - 1, title = r.title, sub = r.sub, has_sub = r.sub ~= "",
				warn = r.warn, can_reset = has_saturn,
				s1 = slot_state(r, 1), s2 = slot_state(r, 2),
				k1 = caps_list(r.slots[1]), k2 = caps_list(r.slots[2]),
			})
		end
		model.kb_rows = out
		fact.kb_rows_n = #out
		fact.kb_saturn_n = #specs
		fact.kb_capturing = capture ~= nil
		fact.kb_conflict = pending ~= nil
		if pending and capture then
			local owner = row_of_keys(pending :: string)
			text.kb_cap_prompt = pretty(pending :: string) .. " is used by " .. (if owner then owner.title else "another binding") .. ". Enter takes it over · Esc cancels"
		elseif capture then
			text.kb_cap_prompt = "Press the keys for " .. capture.row.title .. ", or type them below · Esc cancels"
		end
	end

	local function take(res: any)
		if type(res) ~= "table" or type(res.result) ~= "table" then
			return
		end
		list = res.result
		if type(res.shortcut) == "table" and #res.shortcut > 0 then
			shortcut_cmd = res.shortcut
		end
		local state = list.include
		fact.kb_include = if state == "last" then 0 elseif state == "early" then 1 else 2
		text.kb_include_line = list.include_line or ""
		local main = string.match(list.main_config or "", "[^/]+$") or "your config"
		text.kb_include_hint = if state == "early"
			then "Some of your bindings in " .. main .. " come after Saturn's file and win over it: move this line to the end of " .. main
			else "Saturn's bindings aren't active yet: add this line at the end of " .. main
		rebuild()
		fact.kb_loaded = true
		fact.kb_failed = false
	end

	local function failed(res: any)
		fact.kb_failed = true
		text.kb_error = if type(res) == "table" and type(res.detail) == "string" then res.detail else "saturnctl did not answer"
	end

	local function load()
		run("python3", { BACKEND, "binds-list" }, function(out, code)
			local ok, res = pcall(json.decode, out or "")
			if code == 0 and ok and type(res) == "table" and res.ok == true then
				take(res)
			else
				failed(if ok then res else nil)
			end
			publish()
		end)
	end

	-- Writes Saturn's file from `specs` and takes the list saturnctl answers.
	local function save(done: string?)
		busy = true
		local payload = json.encode({ binds = specs })
		run("python3", { BACKEND, "binds-set" }, function(out, code)
			busy = false
			local ok, res = pcall(json.decode, out or "")
			if code == 0 and ok and type(res) == "table" and res.ok == true then
				take(res)
				if done then
					show_hud(done)
				end
			else
				show_hud(if ok and type(res) == "table" and type(res.detail) == "string" then res.detail else "Could not save the bindings")
				load()
			end
			publish()
		end, { input = payload })
	end

	local function drop_specs(keys: string)
		for i = #specs, 1, -1 do
			if same(specs[i].keys, keys) then
				table.remove(specs, i)
			end
		end
	end

	-- Puts `keys` in the slot being recorded.
	local function apply(keys: string)
		local cap = capture
		if not cap then
			return
		end
		local r, slot = cap.row, cap.slot
		capture = nil
		pending = nil
		local old = r.slots[slot]
		if old and same(old.keys, keys) then
			publish()
			return
		end
		for _, e in r.entries do
			if same(e.keys, keys) then
				show_hud(pretty(keys) .. " is already " .. r.title .. "'s")
				publish()
				return
			end
		end
		local from = row_of_keys(keys)
		drop_specs(keys)
		if old then
			if old.source == "saturn" then
				drop_specs(old.keys)
			elseif r.slots[3 - slot] ~= nil then
				-- A full row: the new key takes this slot, and the user's
				-- (still bound) goes to the row's note.
				replaced[string.lower(old.keys)] = true
				save_replaced()
			end
		end
		local spec: any = { keys = keys, title = r.bind_title }
		if r.n > 0 then
			spec.command = shortcut_command(r.n)
		else
			spec.action = r.action
			spec.options = r.options
		end
		table.insert(specs, spec)
		local done = r.title .. ": " .. pretty(keys)
		if from and from ~= r then
			done ..= ", taken from " .. from.title
		end
		save(done)
	end

	-- A combination pressed or typed while recording.
	local function offer(keys: string)
		if not capture then
			return
		end
		local owner = row_of_keys(keys)
		if owner and owner ~= (capture :: any).row then
			pending = keys
			publish()
			return
		end
		apply(keys)
	end

	---------------------------------------------------------------------------
	-- Events
	---------------------------------------------------------------------------

	local function start(r: Row, slot: number)
		if busy then
			return
		end
		capture = { row = r, slot = slot }
		pending = nil
		text.kb_type = ""
		publish()
	end

	local function cancel()
		if capture then
			capture = nil
			pending = nil
			publish()
		end
	end

	on("kb_slot", function(p)
		local r = shown[(tonumber(arg(p, "r", 1)) or -1) + 1]
		local s = if type(p) == "table" then math.clamp(tonumber(arg(p, "s", 2)) or 1, 1, 2) else 1
		if r then
			start(r, s)
		end
	end)

	-- Right-click: clears a slot Saturn set; one of the user's config stays.
	on("kb_slot_clear", function(p)
		local r = shown[(tonumber(arg(p, "r", 1)) or -1) + 1]
		local s = if type(p) == "table" then math.clamp(tonumber(arg(p, "s", 2)) or 1, 1, 2) else 1
		local e = if r then r.slots[s] else nil
		if not e or busy then
			return
		end
		capture = nil
		if e.source == "saturn" then
			drop_specs(e.keys)
			save(pretty(e.keys) .. " cleared")
		else
			local main = string.match(list.main_config or "", "[^/]+$") or "your config"
			show_hud(pretty(e.keys) .. " is bound in " .. main .. ": remove it there")
		end
	end)

	on("kb_row_reset", function(p)
		local r = shown[(tonumber(arg(p, "r", 1)) or -1) + 1]
		if not r or busy then
			return
		end
		capture = nil
		for _, e in r.entries do
			if e.source == "saturn" then
				drop_specs(e.keys)
			else
				replaced[string.lower(e.keys)] = nil
			end
		end
		save_replaced()
		save(r.title .. " reset")
	end)

	on("kb_reset_all", function()
		if busy then
			return
		end
		capture = nil
		specs = {}
		replaced = {}
		save_replaced()
		save("Saturn's bindings cleared")
	end)

	on("kb_group_pick", function(p)
		local i = tonumber(arg(p, "i", 1))
		if i and GROUPS[i] then
			group_sel = i
			text.kb_q = ""
			capture = nil
			fact.kb_list_gen += 1
			publish()
		end
	end)

	on("text:kb_q", function()
		fact.kb_list_gen += 1
		publish()
	end)

	on("kb_cancel", cancel)
	on("kb_reload", load)

	on("kb_copy_include", function()
		if text.kb_include_line ~= "" then
			pcall(sys.call, "clipboard.set", text.kb_include_line)
			show_hud("Copied: " .. text.kb_include_line)
		end
	end)

	on("submit:kb_type", function(v)
		if not capture then
			return
		end
		local keys = parse_typed(tostring(v or text.kb_type or ""))
		if not keys then
			show_hud("Type keys like Super+Shift+Q")
			return
		end
		offer(keys)
	end)

	-- The wheel, with a modifier held, over the slot being recorded.
	on("kb_wheel", function(p)
		local d = tonumber(arg(p, "d", 1)) or 0
		-- The scene's `key.*`, and what the logic hears held besides.
		local mods = {
			Super = (tonumber(arg(p, "super", 2)) or 0) > 0 or held("Super_L") or held("Super_R"),
			Ctrl = (tonumber(arg(p, "ctrl", 3)) or 0) > 0 or held("Control_L") or held("Control_R"),
			Alt = (tonumber(arg(p, "alt", 4)) or 0) > 0 or held("Alt_L") or held("Alt_R"),
			Shift = (tonumber(arg(p, "shift", 5)) or 0) > 0 or held("Shift_L") or held("Shift_R"),
		}
		if not capture or d == 0 or not (mods.Super or mods.Ctrl or mods.Alt) then
			return
		end
		offer(join_keys(mods, if d > 0 then "WheelScrollUp" else "WheelScrollDown"))
	end)

	local MODIFIER_KEYS: { [string]: boolean } = {
		Super_L = true, Super_R = true, Control_L = true, Control_R = true,
		Alt_L = true, Alt_R = true, Shift_L = true, Shift_R = true, Meta_L = true,
		Meta_R = true, ISO_Level3_Shift = true, ISO_Level5_Shift = true, Caps_Lock = true,
		Num_Lock = true, Hyper_L = true, Hyper_R = true,
	}

	on("key_down", function(name)
		if not capture or type(name) ~= "string" or name == "" or MODIFIER_KEYS[name] then
			return
		end
		if name == "Escape" then
			return -- the scene's rule cancels
		end
		local mods: { [string]: boolean } = {
			Super = held("Super_L") or held("Super_R"),
			Ctrl = held("Control_L") or held("Control_R"),
			Alt = held("Alt_L") or held("Alt_R"),
			Shift = held("Shift_L") or held("Shift_R"),
			ISO_Level3_Shift = held("ISO_Level3_Shift"),
		}
		local plain = not (mods.Super or mods.Ctrl or mods.Alt)
		if plain and (name == "Return" or name == "KP_Enter") then
			-- Enter: takes over the keys waiting for it, or sends the field.
			if pending then
				apply(pending :: string)
			end
			return
		end
		local key = UNSHIFTED[string.lower(name)] or name
		if plain and not binds_alone(key) then
			if #key > 1 or not mods.Shift then
				show_hud("Hold Super, Ctrl or Alt with " .. pretty(key))
			end
			return
		end
		offer(join_keys(mods, key))
	end)

	return { load = load }
end
