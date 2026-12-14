-- The Launcher's logic, required by saturn.luau, which hands it what it
-- shares (`shared`, below) and is given back what it calls: `closed` (from
-- cc_closed), `clips_changed` and `apps_changed`.

return function(shared)

	-- Its results are the Control Center's launcher page, its field a second
	-- level of the pill (saturn.plm). Sources: the apps service, saturnctl's
	-- Windows and native file index, the commands below, the clipboard history,
	-- emoji.luau, and qalc for calculations. All mixes them in sections, a few
	-- each; a tab or a prefix (> commands, : emoji, # clipboard, @ Windows,
	-- / files, = a calculation) searches one. launcher.json keeps how often
	-- each app was launched (which ranks it), the emoji copied lately, and
	-- when qalc last fetched exchange rates.

	-- Heights, as sizes.plm has them.
	local LN_HEAD_H, LN_ITEM_H, LN_MATH_H, LN_STRIP_H, LN_ROW_GAP = 24, 44, 54, 44, 2
	local LN_TILE_H, LN_TILE_GAP, LN_TILE_COLS = 64, 6, 5
	local LN_LIST_MAX, LN_EMPTY_H = 360, 36
	local LN_ROWS_MAX = 64
	local LN_TILES_MAX = 400
	-- How long typing must pause before the list's height follows it (short
	-- enough to feel immediate while still coalescing key repeat), before
	-- file search queries saturnctl, and before qalc is spawned. Tab switches
	-- and Escape resize immediately.
	local LN_SETTLE_MS = 45
	local LN_FILES_MS = 60
	local LN_FILES_RETRY_MS = 400
	local LN_CALC_MS = 120
	local LN_CONFIRM_MS = 4000
	local LN_RATES_EVERY = 7 * 24 * 3600
	local LN_RECENT_EMOJI = 24
	local LN_FILE = "launcher.json"

	-- Tabs: 0 All, 1 Apps, 2 Windows, 3 Commands, 4 Clipboard, 5 Emoji, 6 Files.
	local LN_TABS = 7
	local LN_PREFIX: { [string]: number } = { [">"] = 3, [":"] = 5, ["#"] = 4, ["@"] = 2, ["/"] = 6, ["="] = -1 }
	local FILE_FIG: { [string]: number } = {
		dir = 14,
		file = 15,
		text = 16,
		document = 16,
		code = 17,
		image = 18,
		video = 19,
		audio = 20,
		archive = 21,
	}

	local ln_saved = sys.ask("files.read", LN_FILE, "json") or {}
	local ln_usage: { [string]: number } = if type(ln_saved.apps) == "table" then ln_saved.apps else {}
	local ln_recent: { string } = if type(ln_saved.emoji) == "table" then ln_saved.emoji else {}
	local ln_rates_at: number = tonumber(ln_saved.rates_at) or 0

	local function ln_save()
		sys.call("files.write", LN_FILE, { apps = ln_usage, emoji = ln_recent, rates_at = ln_rates_at })
	end

	local function trim(s: string): string
		return string.match(s, "^%s*(.-)%s*$") or ""
	end

	-- What a search looks in: lower case, punctuation as spaces, a space before
	-- every word. A search word matches the start of one of its words.
	local function ln_hay(...: string?): string
		local parts = {}
		for i = 1, select("#", ...) do
			local p = select(i, ...)
			if type(p) == "string" and p ~= "" then
				table.insert(parts, p)
			end
		end
		return " " .. string.lower((string.gsub(table.concat(parts, " "), "%p", " ")))
	end

	local function ln_words(q: string): { string }
		local words = {}
		for w in string.gmatch((string.gsub(q, "%p", " ")), "%S+") do
			table.insert(words, w)
		end
		return words
	end

	local function ln_match(hay: string, words: { string }): boolean
		for _, w in words do
			if not string.find(hay, " " .. w, 1, true) then
				return false
			end
		end
		return true
	end

	-- 1: the name starts with the search; 2: a word of the name does; 3: else.
	local function ln_rank(lower: string, name_hay: string, q: string, words: { string }): number
		if string.sub(lower, 1, #q) == q then
			return 1
		end
		if words[1] and string.find(name_hay, " " .. words[1], 1, true) then
			return 2
		end
		return 3
	end

	-- The apps, made searchable once each time the service changes them.
	local ln_apps: { any } = {}
	local function ln_index_apps()
		local list = {}
		for _, a in shared.apps() do
			local name = if type(a.local_name) == "string" and a.local_name ~= "" then a.local_name else a.name
			if type(name) == "string" and name ~= "" and type(a.exec) == "string" and a.exec ~= "" then
				local about = if type(a.comment) == "string" and a.comment ~= "" then a.comment else a.generic_name
				table.insert(list, {
					id = a.id or name,
					name = name,
					lower = string.lower(name),
					name_hay = ln_hay(name),
					about = if type(about) == "string" then about else "",
					icon = if type(a.icon) == "string" and a.icon ~= "" then a.icon else shared.generic_icon,
					exec = a.exec,
					hay = ln_hay(name, a.name, a.generic_name, a.comment, a.keywords, a.id),
				})
			end
		end
		ln_apps = list
	end
	if #shared.apps() > 0 then
		ln_index_apps()
	end

	local function ln_used(id: string): number
		return tonumber(ln_usage[id]) or 0
	end

	-- The commands. `confirm`: what the row says after a first press; a second
	-- one within a few seconds runs it.
	local SKIN_NEXT = { liquid = "frosted", frosted = "classic", classic = "liquid" }
	local SKIN_NAME = { liquid = "Liquid", frosted = "Frosted", classic = "Classic" }
	local LN_COMMANDS = {
		{ key = "poweroff", title = "Shut down", words = "shut down power off poweroff halt", fig = 1, confirm = "Press again to shut down" },
		{ key = "reboot", title = "Restart", words = "restart reboot", fig = 2, confirm = "Press again to restart" },
		{ key = "logout", title = "Log out", words = "log out logout sign out exit session quit", fig = 3, confirm = "Press again to log out" },
		{ key = "suspend", title = "Suspend", words = "suspend sleep", fig = 4 },
		{ key = "settings", title = "Open Saturn Settings", words = "settings preferences saturn configure", fig = 5 },
		{ key = "pin", title = "Pin the pill", words = "pin unpin pill bar auto hide autohide", fig = 6 },
		{ key = "skin", title = "Switch Skin", words = "skin theme look appearance liquid frosted classic", fig = 7 },
		{ key = "snap", title = "Take a screenshot", words = "screenshot snap capture screen", fig = 8 },
		{ key = "picker", title = "Pick a colour", words = "colour color picker pipette eyedropper", fig = 9 },
		{ key = "pinboard", title = "Open Pinboard", words = "pinboard board references images", fig = 10 },
		{ key = "reindex", title = "Reindex files", words = "reindex refresh files index search rebuild", fig = 2 },
	}
	for _, c in LN_COMMANDS do
		c.hay = ln_hay(c.title, c.words)
	end

	-- What the rows show, and what each item does: `ln_items[i + 1]` is item i.
	local ln_items: { any } = {}
	local ln_active = false
	local ln_confirm: string? = nil
	local ln_confirm_token = 0
	-- The last calculation qalc answered: { expr, result }.
	local ln_math: { expr: string, result: string }? = nil
	local ln_math_token = 0
	-- The last file search saturnctl answered.
	local ln_files: { query: string, view: number, ready: boolean, indexing: boolean, results: { any } }? = nil
	local ln_files_token = 0
	local ln_settle_token = 0
	local ln_want_h = LN_EMPTY_H
	-- What the last list was a search for: a new one starts at its top, while
	-- a refresh of the same one (a thumbnail arriving, the apps changing)
	-- keeps where it was scrolled to.
	local ln_shown_for = ""

	-- The text in the field, split into the tab it asks for (a prefix) and
	-- what to search: { view, q (lower case), expr (as typed), math_only }.
	local function ln_query()
		local raw = trim(text.ln_q or "")
		local view = fact.ln_tab
		local math_only = false
		local p = LN_PREFIX[string.sub(raw, 1, 1)]
		if p then
			raw = trim(string.sub(raw, 2))
			if p < 0 then
				math_only = true
				view = 0
			else
				view = p
			end
		end
		return { view = view, q = string.lower(raw), expr = raw, math_only = math_only }
	end

	-- Whether to ask qalc: `=` first, or what reads like a calculation (it has
	-- a digit, and starts with one, a bracket or a sign, or with a function:
	-- `sqrt(2)`). qalc makes something of any word ("firefox" is 0 B).
	local function ln_is_math(q): boolean
		if q.math_only then
			return q.expr ~= ""
		end
		local e = q.expr
		if not string.find(e, "%d") then
			return false
		end
		return string.match(e, "^[%d%.%(%-%+]") ~= nil or string.match(e, "^%a+%s*%(") ~= nil
	end

	local function ln_build()
		local q = ln_query()
		fact.ln_view = q.view
		local words = ln_words(q.q)
		local rows, items = {}, {}
		local y = 0
		local function place(h: number): number
			local top = if #rows == 0 then 0 else y + LN_ROW_GAP
			y = top + h
			return top
		end
		local function head(title: string)
			if #rows >= LN_ROWS_MAX then
				return
			end
			place(LN_HEAD_H)
			table.insert(rows, { key = "h" .. #rows, kind = 0, item = -1, title = title, sub = "", has_sub = false, icon = "", has_icon = false, fig = 0, warn = false })
		end
		local function item(what, title: string, sub: string, icon: string, fig: number, warn: boolean?, kind: number?)
			if #rows >= LN_ROWS_MAX then
				return
			end
			local k = kind or 1
			local top = place(if k == 2 then LN_MATH_H else LN_ITEM_H)
			what.top, what.bot = top, y
			table.insert(items, what)
			table.insert(rows, {
				key = "i" .. #rows, kind = k, item = #items - 1, title = title, sub = sub, has_sub = sub ~= "",
				icon = icon, has_icon = icon ~= "", fig = fig, warn = warn == true,
			})
		end
		-- The strip after the rows (All's last section).
		local strip_cells, strip_item = {}, 0
		local function strip(list: { any })
			if #list == 0 then
				return
			end
			local top = place(LN_STRIP_H)
			strip_item = #items
			for k = 1, math.min(#list, 8) do
				local e = list[k]
				strip_cells[k] = { ch = e[1] }
				table.insert(items, { kind = "emoji", e = e, top = top, bot = y })
			end
		end

		-- Each source, ranked, at most `max`.
		local function apps(max: number)
			local found = {}
			for _, a in ln_apps do
				if #words == 0 or ln_match(a.hay, words) then
					table.insert(found, { a = a, rank = if #words == 0 then 1 else ln_rank(a.lower, a.name_hay, q.q, words), used = ln_used(a.id) })
				end
			end
			table.sort(found, function(x, z)
				if x.rank ~= z.rank then
					return x.rank < z.rank
				end
				if x.used ~= z.used then
					return x.used > z.used
				end
				return x.a.lower < z.a.lower
			end)
			local out = {}
			for i = 1, math.min(#found, max) do
				out[i] = found[i].a
			end
			return out
		end
		local ws_by_id = {}
		for _, w in shared.workspaces() do
			ws_by_id[w.id] = w
		end
		local function wins(max: number)
			local out = {}
			for _, win in shared.windows() do
				local app = win.app_id or ""
				local app_name = shared.app_names()[string.lower(app)] or app
				local hay = ln_hay(win.title, app, app_name)
				if #words == 0 or ln_match(hay, words) then
					local ws = ws_by_id[win.workspace_id or ""]
					local where = if ws then `Workspace {ws.index}` .. (if ws.output then " · " .. ws.output else "") else ""
					table.insert(out, {
						win = win,
						title = if type(win.title) == "string" and win.title ~= "" then win.title else app_name,
						sub = (if app_name ~= "" then app_name .. " · " else "") .. where,
						icon = shared.icon_for(app),
					})
					if #out >= max then
						break
					end
				end
			end
			return out
		end
		local function commands(max: number)
			local out = {}
			for _, c in LN_COMMANDS do
				if #words == 0 or ln_match(c.hay, words) then
					table.insert(out, c)
					if #out >= max then
						break
					end
				end
			end
			return out
		end
		local function clips(max: number)
			local out = {}
			for _, r in shared.clips() do
				if #words == 0 or ln_match(ln_hay(r.words), words) then
					table.insert(out, r)
					if #out >= max then
						break
					end
				end
			end
			return out
		end
		local function command_row(c)
			local title, sub = c.title, ""
			if c.key == "pin" then
				title = if fact.pinned then "Unpin the pill" else "Pin the pill"
				sub = if fact.pinned then "Hide it below the edge until the pointer brings it back" else "Keep its strip of the screen"
			elseif c.key == "skin" then
				sub = `{SKIN_NAME[fact.skin] or fact.skin} → {SKIN_NAME[SKIN_NEXT[fact.skin] or "liquid"]}`
			end
			local confirming = ln_confirm == c.key
			item({ kind = "command", c = c }, if confirming then c.confirm else title, sub, "", c.fig, confirming)
		end
		local function app_row(a)
			item({ kind = "app", a = a }, a.name, a.about, a.icon, 0)
		end
		local function win_row(w)
			item({ kind = "window", win = w.win }, w.title, w.sub, w.icon, 13)
		end
		local function clip_row(r)
			local thumb = if r.image and r.thumb ~= "" then r.thumb else ""
			item({ kind = "clip", r = r }, r.words, "", thumb, 11)
		end
		local function file_row(f)
			local fig = FILE_FIG[f.kind or "file"] or 15
			local title = if type(f.name) == "string" and f.name ~= "" then f.name else (f.path or "")
			local sub = if type(f.dir) == "string" then f.dir else ""
			item({ kind = "file", f = f }, title, sub, "", fig)
		end
		local function matched_files(max: number)
			if not ln_files or ln_files.query ~= q.q or type(ln_files.results) ~= "table" then
				return {}
			end
			local out = {}
			for i = 1, math.min(#ln_files.results, max) do
				out[i] = ln_files.results[i]
			end
			return out
		end

		local grid = q.view == 5
		local tiles = {}
		local math_row = ln_math ~= nil and ln_math.expr == q.expr and ln_is_math(q)

		if grid then
			local list
			if q.q == "" then
				list = {}
				local seen = {}
				for _, ch in ln_recent do
					for _, e in shared.emoji.list do
						if e[1] == ch then
							table.insert(list, e)
							seen[ch] = true
							break
						end
					end
				end
				for _, e in shared.emoji.list do
					if #list >= LN_TILES_MAX then
						break
					end
					if not seen[e[1]] then
						table.insert(list, e)
					end
				end
			else
				list = shared.emoji_matches(q.q, LN_TILES_MAX)
			end
			for i, e in list do
				local r = math.floor((i - 1) / LN_TILE_COLS)
				local top = r * (LN_TILE_H + LN_TILE_GAP)
				table.insert(items, { kind = "emoji", e = e, top = top, bot = top + LN_TILE_H })
				tiles[i] = { key = e[1], ch = e[1], name = e[2] }
			end
		elseif q.view == 0 then
			if math_row and ln_math then
				item({ kind = "math", result = ln_math.result }, ln_math.result, q.expr, "", 12, false, 2)
			end
			if q.math_only then
				-- Only the calculation.
			elseif q.q == "" then
				-- Nothing typed: the apps used most.
				local list = {}
				for _, a in ln_apps do
					if ln_used(a.id) > 0 then
						table.insert(list, a)
					end
				end
				table.sort(list, function(x, z)
					return ln_used(x.id) > ln_used(z.id)
				end)
				if #list > 0 then
					head("Frequent")
					for i = 1, math.min(#list, 8) do
						app_row(list[i])
					end
				end
			else
				local a, w, f, c, k = apps(5), wins(3), matched_files(5), commands(3), clips(3)
				if #a > 0 then
					head("Apps")
					for _, x in a do
						app_row(x)
					end
				end
				if #w > 0 then
					head("Windows")
					for _, x in w do
						win_row(x)
					end
				end
				if #f > 0 then
					head("Files")
					for _, x in f do
						file_row(x)
					end
				end
				if #c > 0 then
					head("Commands")
					for _, x in c do
						command_row(x)
					end
				end
				if #k > 0 then
					head("Clipboard")
					for _, x in k do
						clip_row(x)
					end
				end
				local e = shared.emoji_matches(q.q, 8)
				if #e > 0 then
					head("Emoji")
					strip(e)
				end
			end
		elseif q.view == 1 then
			for _, x in apps(LN_ROWS_MAX) do
				app_row(x)
			end
		elseif q.view == 2 then
			for _, x in wins(LN_ROWS_MAX) do
				win_row(x)
			end
		elseif q.view == 3 then
			for _, x in commands(LN_ROWS_MAX) do
				command_row(x)
			end
		elseif q.view == 4 then
			for _, x in clips(LN_ROWS_MAX) do
				clip_row(x)
			end
		elseif q.view == 6 then
			for _, x in matched_files(LN_ROWS_MAX) do
				file_row(x)
			end
		end

		ln_items = items
		fact.ln_grid = grid
		if grid then
			model.ln_emojis = tiles
			fact.ln_emojis_n = #tiles
			local r = math.ceil(#tiles / LN_TILE_COLS)
			y = if r == 0 then 0 else r * LN_TILE_H + (r - 1) * LN_TILE_GAP
		else
			model.ln_rows = rows
			fact.ln_rows_n = #rows
			model.ln_strip = strip_cells
			fact.ln_strip_n = #strip_cells
			fact.ln_strip_item = strip_item
		end
		local empty = #items == 0
		text.ln_empty = if not empty then ""
			elseif q.math_only then (if q.expr == "" then "Type a calculation" else "…")
			elseif q.q == "" and q.view == 0 then "Type to search apps, files, Windows, commands, clipboard, emoji, or math"
			elseif q.view == 2 and q.q == "" then "No open Windows"
			elseif q.view == 4 and q.q == "" then "Nothing copied yet"
			elseif q.view == 6 then (
				if ln_files == nil or (not ln_files.ready and ln_files.indexing) then "Indexing files…"
				elseif not ln_files.ready then "File index unavailable (is saturnctl running?)"
				elseif q.q == "" then "No files indexed"
				else "No matching files"
			)
			else "No results"
		ln_want_h = if empty then LN_EMPTY_H else math.clamp(y, LN_EMPTY_H, LN_LIST_MAX)
		fact.ln_content_h = if empty then 0 else y
		if fact.ln_sel >= #items then
			fact.ln_sel = math.max(#items - 1, 0)
		end
		local shown_for = q.view .. "\n" .. (if q.math_only then "=" else "") .. q.q
		if shown_for ~= ln_shown_for then
			ln_shown_for = shown_for
			fact.ln_gen += 1
		end
	end

	-- The list's height follows its rows immediately on discrete actions (tab
	-- switch, open, clear) and after a brief pause while typing.
	local function ln_settle(now: boolean)
		ln_settle_token += 1
		local token = ln_settle_token
		local function apply()
			if token == ln_settle_token and ln_active and fact.ln_list_h ~= ln_want_h then
				shared.moving(true)
				fact.ln_list_h = ln_want_h
			end
		end
		if now then
			apply()
		else
			after(LN_SETTLE_MS, apply)
		end
	end

	-- qalc, once typing pauses; an answer to an older text is dropped. Exchange
	-- rates are fetched with it when the last fetch is a week old.
	local function ln_calc()
		ln_math_token += 1
		local token = ln_math_token
		local q = ln_query()
		if not ln_is_math(q) then
			return
		end
		local expr = q.expr
		after(LN_CALC_MS, function()
			if token ~= ln_math_token or not ln_active then
				return
			end
			local args = { "-t", expr }
			local now = os.time()
			if now - ln_rates_at > LN_RATES_EVERY then
				table.insert(args, 1, "-e")
				ln_rates_at = now
				ln_save()
			end
			run("qalc", args, function(out, code)
				if token ~= ln_math_token or not ln_active then
					return
				end
				local result = trim(string.match(out or "", "^[^\n]*") or "")
				if code == 0 and result ~= "" and result ~= expr then
					ln_math = { expr = expr, result = result }
				else
					ln_math = nil
				end
				ln_build()
				ln_settle(true)
			end)
		end)
	end

	-- File search via saturnctl's native index; debounced while typing, immediate
	-- on tab switches. Answers to older queries are dropped.
	local function ln_search_files(now: boolean?)
		ln_files_token += 1
		local token = ln_files_token
		local q = ln_query()
		local want = (q.view == 6) or (q.view == 0 and not q.math_only and #q.q >= 2)
		if not want then
			return
		end
		local limit = if q.view == 6 then 40 else 5
		if ln_files and ln_files.ready and ln_files.query == q.q and (ln_files.view == q.view or (q.view == 0 and ln_files.view == 6)) then
			return
		end
		local query_str = q.q
		local view_id = q.view
		local function query_now()
			if token ~= ln_files_token or not ln_active then
				return
			end
			run("saturnctl", { "search-files", "--limit", tostring(limit), "--", query_str }, function(out, code)
				if token ~= ln_files_token or not ln_active then
					return
				end
				if code == 0 and type(out) == "string" and out ~= "" then
					local ok, res = pcall(json.decode, out)
					if ok and type(res) == "table" then
						ln_files = {
							query = query_str,
							view = view_id,
							ready = res.ready == true,
							indexing = res.indexing == true,
							results = if type(res.results) == "table" then res.results else {},
						}
						ln_build()
						ln_settle(true)
						-- If the daemon is still finishing its initial walk, retry shortly.
						if not ln_files.ready and ln_files.indexing then
							after(LN_FILES_RETRY_MS, function()
								if token == ln_files_token and ln_active then
									ln_files = nil
									ln_search_files(true)
								end
							end)
						end
						return
					end
				end
				ln_files = { query = query_str, view = view_id, ready = false, indexing = false, results = {} }
				ln_build()
				ln_settle(true)
			end)
		end
		if now then
			query_now()
		else
			after(LN_FILES_MS, query_now)
		end
	end

	local function ln_refresh(now: boolean?)
		fact.ln_sel = 0
		ln_build()
		ln_settle(now == true)
		ln_search_files(now)
		ln_calc()
	end

	local function ln_open(tab: number?)
		if ln_active then
			return
		end
		ln_active = true
		ln_shown_for = ""
		ln_confirm = nil
		ln_math = nil
		ln_files = nil
		fact.ln_tab = tab or 0
		fact.ln_sel = 0
		text.ln_q = ""
		if #ln_apps == 0 then
			ln_index_apps()
		end
		shared.load_clips()
		ln_build()
		ln_settle(true)
		ln_search_files(true)
		-- Once the field is shown (it is only while the Launcher is open).
		after(60, function()
			if ln_active then
				focus("ln_q")
			end
		end)
	end

	local function ln_closed()
		ln_active = false
		ln_confirm = nil
		ln_files = nil
		ln_math_token += 1
		ln_files_token += 1
	end

	local function clips_changed()
		if ln_active then
			ln_build()
			ln_settle(true)
		end
	end

	local function apps_changed()
		ln_index_apps()
		if ln_active then
			ln_build()
		end
	end

	local function ln_close()
		shared.moving()
		fact.cc_open = false
		shared.cc_closed()
	end

	-- Opens the Launcher on monitor copy `s`, or closes it: what the search
	-- button does (`pleamar --say saturn "emit ln_toggle 0"`).
	on("ln_toggle", function(s)
		local scr = shared.arg(s, "s")
		if ln_active and fact.cc_screen == scr then
			ln_close()
			return
		end
		shared.moving()
		shared.picker_close()
		fact.toolbar_open = false
		if fact.notif_open then
			fact.notif_open = false
		end
		fact.cc_page = "launcher"
		fact.cc_screen = scr
		fact.cc_open = true
		ln_open()
	end)

	-- Opened by the search button (a rule: it sets `cc_page` and `cc_open`).
	on("fact:cc_open", function(open)
		if open and fact.cc_page == "launcher" then
			ln_open()
		end
	end)
	on("fact:cc_page", function(page)
		if page == "launcher" and fact.cc_open then
			ln_open()
		elseif ln_active and page ~= "launcher" then
			ln_closed()
		end
	end)

	on("text:ln_q", function()
		if ln_active then
			ln_refresh()
		end
	end)

	local function ln_run_command(c)
		local scr = fact.cc_screen
		if c.confirm and ln_confirm ~= c.key then
			ln_confirm = c.key
			ln_confirm_token += 1
			local token = ln_confirm_token
			ln_build()
			after(LN_CONFIRM_MS, function()
				if token == ln_confirm_token and ln_active then
					ln_confirm = nil
					ln_build()
				end
			end)
			return
		end
		ln_close()
		if c.confirm or c.key == "suspend" then
			-- After the glass has closed.
			after(shared.grow_ms, function()
				local ok, err = pcall(sys.call, "session." .. c.key)
				if not ok then
					log("launcher: session." .. c.key .. " failed: " .. tostring(err))
				end
			end)
		elseif c.key == "settings" then
			shared.open_settings()
		elseif c.key == "pin" then
			fact.pinned = not fact.pinned
			shared.save_settings()
		elseif c.key == "skin" then
			fact.skin = SKIN_NEXT[fact.skin] or "liquid"
			shared.save_settings()
		elseif c.key == "snap" then
			shared.open_snap(scr)
		elseif c.key == "picker" then
			-- The picker stands on the toolbar.
			fact.toolbar_screen = scr
			fact.toolbar_open = true
			after(shared.grow_ms, function()
				if fact.toolbar_open and not fact.picker_open then
					shared.picker_toggle()
				end
			end)
		elseif c.key == "pinboard" then
			shared.open_pinboard()
		elseif c.key == "reindex" then
			ln_files = nil
			run("saturnctl", { "reindex-files" }, nil, { output = false })
		end
	end

	local function ln_activate(i: number, keep: boolean)
		local it = ln_items[i + 1]
		if not it then
			return
		end
		if it.kind == "app" then
			local a = it.a
			local ok, err = pcall(sys.call, "apps.launch", a.exec)
			if not ok then
				log("launcher: could not launch " .. a.name .. ": " .. tostring(err))
			end
			ln_usage[a.id] = ln_used(a.id) + 1
			ln_save()
			ln_close()
		elseif it.kind == "window" then
			run("saturnctl", { "focus-window", tostring(it.win.id) }, nil, { output = false })
			ln_close()
		elseif it.kind == "command" then
			ln_run_command(it.c)
		elseif it.kind == "clip" then
			run("sh", { shared.clip_script, "copy", it.r.id }, nil, { output = false })
			ln_close()
		elseif it.kind == "emoji" then
			local ch = it.e[1]
			run("wl-copy", { ch }, nil, { output = false })
			local recent = { ch }
			for _, c in ln_recent do
				if c ~= ch and #recent < LN_RECENT_EMOJI then
					table.insert(recent, c)
				end
			end
			ln_recent = recent
			ln_save()
			if not keep then
				ln_close()
			end
		elseif it.kind == "math" then
			run("wl-copy", { it.result }, nil, { output = false })
			if not keep then
				ln_close()
			end
		elseif it.kind == "file" then
			local target = if keep and not it.f.is_dir and type(it.f.parent) == "string" and it.f.parent ~= ""
				then it.f.parent
				else it.f.path
			if type(target) == "string" and target ~= "" then
				run("xdg-open", { target }, nil, { output = false })
			end
			ln_close()
		end
	end

	on("ln_pick", function(i)
		ln_activate(shared.arg(i, "i"), false)
	end)
	on("ln_keep", function(i)
		ln_activate(shared.arg(i, "i"), true)
	end)
	on("ln_submit", function()
		ln_activate(fact.ln_sel, false)
	end)
	on("ln_submit_keep", function()
		ln_activate(fact.ln_sel, true)
	end)

	on("ln_move", function(d)
		local n = #ln_items
		if n == 0 then
			return
		end
		local sel = math.clamp(fact.ln_sel + shared.arg(d, "d"), 0, n - 1)
		fact.ln_sel = sel
		local it = ln_items[sel + 1]
		fact.ln_sel_top = it.top or 0
		fact.ln_sel_bot = it.bot or 0
		fact.ln_sel_gen += 1
	end)

	-- A tab: the one chosen wins over a prefix typed in the field.
	local function ln_set_tab(t: number)
		fact.ln_tab = t
		local raw = trim(text.ln_q or "")
		if LN_PREFIX[string.sub(raw, 1, 1)] then
			text.ln_q = trim(string.sub(raw, 2))
		end
		ln_refresh(true)
	end
	on("ln_tab_pick", function(i)
		ln_set_tab(math.clamp(shared.arg(i, "i"), 0, LN_TABS - 1))
	end)
	on("ln_tab_step", function(d)
		ln_set_tab((fact.ln_view + shared.arg(d, "d")) % LN_TABS)
	end)

	-- Escape: clears the field, or closes the Launcher when it is empty.
	on("ln_escape", function()
		if trim(text.ln_q or "") ~= "" then
			text.ln_q = ""
			ln_refresh(true)
			return
		end
		ln_close()
	end)

	-- A keyboard shortcut (saturn.luau, `shortcut`): opens the Launcher on
	-- copy `scr`, on tab `tab` (0 All … 5 Emoji), or closes it when it is open
	-- there on that tab already.
	local function toggle(scr: number, tab: number)
		if ln_active and fact.cc_screen == scr and fact.ln_view == tab then
			ln_close()
			return
		end
		if not (ln_active and fact.cc_screen == scr) then
			shared.moving()
			shared.picker_close()
			fact.toolbar_open = false
			if fact.notif_open then
				fact.notif_open = false
			end
			fact.cc_page = "launcher"
			fact.cc_screen = scr
			fact.cc_open = true
			ln_open(tab)
			return
		end
		ln_set_tab(tab)
	end

	return { closed = ln_closed, clips_changed = clips_changed, apps_changed = apps_changed, toggle = toggle }
end
