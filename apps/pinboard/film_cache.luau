--!strict
-- The filmstrip's thumbnail cache, required by pinboard.luau.
--
-- `video_feed.py thumbs` extracts a video's frames as small JPEGs, a chunk of
-- consecutive frames at a time, into a folder of that video's own under
-- $XDG_RUNTIME_DIR/pinboard-thumbs/ (named from its resolved path, size and
-- mtime, so it belongs to this window's session copy of the video). This
-- keeps which frame is which file, per video, and bounds it: past
-- `max_frames` frames in all, the chunks used longest ago are forgotten and
-- their files deleted. The chunks the filmstrip shows (`show`) and the
-- chunks being fetched are never evicted, whatever their age.
--
-- A video's whole folder is deleted when no item on the board shows it any
-- more (`drop`, `retain`) and every video's when the board is replaced
-- (`clear`).
--
-- Fetching and deleting run as separate processes, so each video is a small
-- state machine that never lets the two overlap on the same files:
--
-- - A chunk whose files are being deleted (evicted) is not fetched until the
--   deletion has finished; asked meanwhile, the fetch waits and then runs.
--   Otherwise `thumbs` would answer with the JPEGs about to go, and the
--   cache would hold paths to missing files.
-- - A dropped video whose chunks are still being fetched is `doomed`: its
--   folder is deleted only once the last fetch has answered (what those
--   fetches wrote goes with it, never counted), and its folder is `wiping`
--   while that runs. A fetch asked meanwhile (the item came back with undo)
--   waits until the folder is gone, then runs. So no late answer is left
--   outside the count, and no deletion races a fetch of the same files.

type Chunk = { frames: { [number]: string }, count: number, used: number }
type Wanted = { args: { string }, on_added: () -> () }
type Video = {
	dir: string?,
	chunks: { [number]: Chunk },
	-- Chunks being fetched, and how many.
	inflight: { [number]: boolean },
	nflight: number,
	-- Chunks whose files are being deleted.
	deleting: { [number]: boolean },
	-- Dropped: its folder goes once nothing is fetched any more.
	doomed: boolean,
	-- Its whole folder is being deleted.
	wiping: boolean,
	-- Fetches asked while their chunk (or the folder) was being deleted.
	waiting: { [number]: Wanted },
}

return function(opts: { feeder: string, chunk: number, max_frames: number })
	local FEEDER = opts.feeder
	local CHUNK = opts.chunk
	local MAX_FRAMES = opts.max_frames

	local videos: { [string]: Video } = {}
	local total = 0
	local clock = 0
	-- The video and the chunk starts the filmstrip shows.
	local shown_abs: string? = nil
	local shown: { [number]: boolean } = {}

	local cache = {}

	local function chunk_of(frame: number): number
		return math.floor(frame / CHUNK) * CHUNK
	end

	local function entry(abs: string): Video
		local v = videos[abs]
		if not v then
			local fresh: Video = {
				dir = nil,
				chunks = {},
				inflight = {},
				nflight = 0,
				deleting = {},
				doomed = false,
				wiping = false,
				waiting = {},
			}
			videos[abs] = fresh
			return fresh
		end
		return v
	end

	-- Runs the fetches that waited for a deletion of `abs` to finish, and
	-- forgets an entry that holds nothing and has no folder any more.
	local function settle(abs: string, v: Video)
		if videos[abs] ~= v or v.doomed or v.wiping then
			return
		end
		local ready: { [number]: Wanted } = {}
		for start, w in v.waiting do
			if not v.deleting[start] then
				ready[start] = w
			end
		end
		for start, w in ready do
			v.waiting[start] = nil
			cache.fetch(abs, start, w.args, w.on_added)
		end
		if
			v.dir == nil
			and v.nflight == 0
			and next(v.chunks) == nil
			and next(v.deleting) == nil
			and next(v.waiting) == nil
		then
			videos[abs] = nil
		end
	end

	-- Deletes a doomed video's folder, once nothing is fetched any more.
	local function wipe(abs: string, v: Video)
		if not v.doomed or v.nflight > 0 or v.wiping then
			return
		end
		v.doomed = false
		local dir = v.dir
		v.dir = nil
		if not dir then
			settle(abs, v)
			return
		end
		v.wiping = true
		run("python3", { FEEDER, "drop-thumbs", dir :: string, "--all" }, function()
			v.wiping = false
			if v.doomed then
				wipe(abs, v)
			else
				settle(abs, v)
			end
		end)
	end

	-- Forgets the least recently used chunks until the cache is within its
	-- cap, sparing the ones on screen and the ones being fetched.
	local function evict()
		while total > MAX_FRAMES do
			local victim_abs: string? = nil
			local victim_start = 0
			local oldest = math.huge
			for abs, v in videos do
				for start, c in v.chunks do
					local on_screen = abs == shown_abs and shown[start] == true
					if c.used < oldest and not v.inflight[start] and not on_screen then
						oldest = c.used
						victim_abs = abs
						victim_start = start
					end
				end
			end
			if victim_abs == nil then
				return
			end
			local abs = victim_abs :: string
			local v = videos[abs]
			local start = victim_start
			local c = v.chunks[start]
			v.chunks[start] = nil
			total -= c.count
			local args = { FEEDER, "drop-thumbs", v.dir or "" }
			for f in c.frames do
				table.insert(args, tostring(f))
			end
			-- An empty chunk (ffmpeg gave no frames) has no files to delete.
			if v.dir and #args > 3 then
				v.deleting[start] = true
				run("python3", args, function()
					v.deleting[start] = nil
					settle(abs, v)
				end)
			end
		end
	end

	-- The file of frame `frame` of `abs`, if it is cached.
	function cache.frame(abs: string, frame: number): string?
		local v = videos[abs]
		if not v then
			return nil
		end
		local c = v.chunks[chunk_of(frame)]
		return if c then c.frames[frame] else nil
	end

	-- The filmstrip shows frames `first`..`last` of `abs` (no arguments: it
	-- is closed). Their chunks are marked as just used, and are not evicted
	-- until it shows others.
	function cache.show(abs: string?, first: number?, last: number?)
		shown_abs = abs
		shown = {}
		if abs == nil or first == nil or last == nil then
			return
		end
		local v = videos[abs]
		local s = chunk_of(first)
		while s <= last do
			shown[s] = true
			local c = if v then v.chunks[s] else nil
			if c then
				clock += 1
				c.used = clock
			end
			s += CHUNK
		end
	end

	-- Whether frames `first`..`last` (one chunk) are all cached.
	function cache.has_all(abs: string, first: number, last: number): boolean
		local v = videos[abs]
		local c = if v then v.chunks[chunk_of(first)] else nil
		if not c then
			return false
		end
		for f = first, last do
			if c.frames[f] == nil then
				return false
			end
		end
		return true
	end

	-- Asks the feeder for the chunk starting at `start` (`args` are its
	-- `thumbs` arguments after the path) unless it is already being fetched;
	-- `on_added` is called when new frames arrived. While the chunk's files,
	-- or the video's folder, are being deleted, it waits for that to finish.
	function cache.fetch(abs: string, start: number, args: { string }, on_added: () -> ())
		local v = entry(abs)
		-- Checked before the in-flight one: a dropped video's fetch still
		-- running will be thrown away with its folder, so a fetch asked again
		-- (the item came back with undo) must wait and run after, not count
		-- on it.
		if v.doomed or v.wiping or v.deleting[start] then
			v.waiting[start] = { args = args, on_added = on_added }
			return
		end
		if v.inflight[start] then
			return
		end
		v.inflight[start] = true
		v.nflight += 1
		local full = { FEEDER, "thumbs", abs }
		for _, a in args do
			table.insert(full, a)
		end
		run("python3", full, function(out, code)
			v.inflight[start] = nil
			v.nflight -= 1
			local ok, res = false, nil
			if code == 0 and out and out ~= "" then
				ok, res = pcall(json.decode, out)
			end
			local dir = if ok and type(res) == "table" and type(res.dir) == "string" then res.dir else nil
			if dir then
				v.dir = dir
			end
			if v.doomed then
				-- Dropped while it was fetched: what it wrote goes with the
				-- folder, once the last fetch has answered.
				wipe(abs, v)
				return
			end
			if not ok or type(res) ~= "table" or res.ok ~= true or type(res.files) ~= "table" then
				settle(abs, v)
				return
			end
			local c = v.chunks[start]
			if not c then
				c = { frames = {}, count = 0, used = 0 }
				v.chunks[start] = c
			end
			local chunk = c :: Chunk
			local added = false
			for k, path in res.files do
				local fn = tonumber(k)
				if fn ~= nil and chunk_of(fn) == start and type(path) == "string" and path ~= "" then
					if chunk.frames[fn] == nil then
						chunk.count += 1
						total += 1
					end
					chunk.frames[fn] = path
					added = true
				end
			end
			clock += 1
			chunk.used = clock
			evict()
			if added then
				on_added()
			end
		end)
	end

	-- Forgets `abs` and deletes its folder (once its fetches have answered).
	function cache.drop(abs: string)
		local v = videos[abs]
		if not v then
			return
		end
		-- Dropped again (redo after undo) before its folder went: cancel what
		-- was asked since, or it would run after the wipe and fetch the
		-- removed video's thumbnails again.
		v.waiting = {}
		if v.doomed then
			return
		end
		for _, c in v.chunks do
			total -= c.count
		end
		v.chunks = {}
		v.waiting = {}
		v.doomed = true
		wipe(abs, v)
	end

	-- Drops every video that no video item of `items` shows: call it after
	-- items left the board (deleted, or taken away by undo or redo). Two
	-- items can show the same file; its thumbnails stay while one does.
	function cache.retain(items: { any })
		local kept: { [string]: boolean } = {}
		for _, it in items do
			if it.is_video and type(it.abs) == "string" then
				kept[it.abs] = true
			end
		end
		local gone = {}
		for abs in videos do
			if not kept[abs] then
				table.insert(gone, abs)
			end
		end
		for _, abs in gone do
			cache.drop(abs)
		end
	end

	-- Forgets every video and deletes their folders (a new board).
	function cache.clear()
		cache.retain({})
	end

	-- The number of frames counted, and whether a fetch or a deletion is
	-- still pending (for tests).
	function cache.stats(): (number, boolean)
		local busy = false
		for _, v in videos do
			if v.nflight > 0 or v.wiping or v.doomed or next(v.deleting) ~= nil or next(v.waiting) ~= nil then
				busy = true
			end
		end
		return total, busy
	end

	return cache
end
