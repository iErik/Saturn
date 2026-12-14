--!strict
-- The filmstrip's thumbnail cache, required by pinboard.luau.
--
-- `video_feed.py thumbs` extracts a video's frames as small JPEGs, a chunk of
-- consecutive frames at a time, into a folder of that video's own under
-- $XDG_RUNTIME_DIR/pinboard-thumbs/ (named from its resolved path, size and
-- mtime, so it belongs to this window's session copy of the video). This
-- keeps which frame is which file, per video, and bounds it: past
-- `max_frames` frames in all, the chunks used longest ago are forgotten and
-- their files deleted. The visible chunks are touched every time the
-- filmstrip is drawn, so they are always the newest and never the ones
-- evicted (the cap is many chunks). A chunk being fetched is never evicted.
--
-- A video's whole folder is deleted when its item leaves the board (`drop`)
-- and every video's when the board is replaced (`clear`). A fetch that
-- answers after its video was dropped deletes what it wrote.

type Chunk = { frames: { [number]: string }, count: number, used: number }
type Video = { dir: string?, chunks: { [number]: Chunk }, inflight: { [number]: boolean } }

return function(opts: { feeder: string, chunk: number, max_frames: number })
	local FEEDER = opts.feeder
	local CHUNK = opts.chunk
	local MAX_FRAMES = opts.max_frames

	local videos: { [string]: Video } = {}
	local total = 0
	local clock = 0

	local function drop_files(dir: string, frames: { string }?)
		local args = { FEEDER, "drop-thumbs", dir }
		if frames then
			for _, f in frames do
				table.insert(args, f)
			end
		end
		run("python3", args, nil, { output = false })
	end

	local function chunk_of(frame: number): number
		return math.floor(frame / CHUNK) * CHUNK
	end

	-- Forgets the least recently used chunks until the cache is within its cap.
	local function evict()
		while total > MAX_FRAMES do
			local victim_abs: string? = nil
			local victim_start = 0
			local oldest = math.huge
			for abs, v in videos do
				for start, c in v.chunks do
					if c.used < oldest and not v.inflight[start] then
						oldest = c.used
						victim_abs = abs
						victim_start = start
					end
				end
			end
			if victim_abs == nil then
				return
			end
			local v = videos[victim_abs]
			local c = v.chunks[victim_start]
			v.chunks[victim_start] = nil
			total -= c.count
			if v.dir then
				local names = {}
				for f in c.frames do
					table.insert(names, tostring(f))
				end
				drop_files(v.dir :: string, names)
			end
		end
	end

	local cache = {}

	-- The file of each frame of `abs` that is cached, by frame number.
	function cache.frame(abs: string, frame: number): string?
		local v = videos[abs]
		if not v then
			return nil
		end
		local c = v.chunks[chunk_of(frame)]
		return if c then c.frames[frame] else nil
	end

	-- Marks the chunk holding `frame` as just used (it is on screen).
	function cache.touch(abs: string, frame: number)
		local v = videos[abs]
		local c = if v then v.chunks[chunk_of(frame)] else nil
		if c then
			clock += 1
			c.used = clock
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
	-- `on_added` is called when new frames arrived.
	function cache.fetch(abs: string, start: number, args: { string }, on_added: () -> ())
		local v = videos[abs]
		if not v then
			v = { dir = nil, chunks = {}, inflight = {} }
			videos[abs] = v
		end
		local mine: Video = v
		if mine.inflight[start] then
			return
		end
		mine.inflight[start] = true
		local full = { FEEDER, "thumbs", abs }
		for _, a in args do
			table.insert(full, a)
		end
		run("python3", full, function(out, code)
			mine.inflight[start] = nil
			local ok, res = false, nil
			if code == 0 and out and out ~= "" then
				ok, res = pcall(json.decode, out)
			end
			local dir = if ok and type(res) == "table" and type(res.dir) == "string" then res.dir else nil
			if videos[abs] ~= mine then
				-- Dropped while it was fetched: delete what it wrote, unless the
				-- video came back meanwhile (its folder is then that entry's).
				if dir and videos[abs] == nil then
					drop_files(dir)
				end
				return
			end
			if not ok or type(res) ~= "table" or res.ok ~= true or type(res.files) ~= "table" then
				return
			end
			if dir then
				mine.dir = dir
			end
			local c = mine.chunks[start]
			if not c then
				c = { frames = {}, count = 0, used = 0 }
				mine.chunks[start] = c
			end
			local added = false
			for k, path in res.files do
				local fn = tonumber(k)
				if fn ~= nil and chunk_of(fn) == start and type(path) == "string" and path ~= "" then
					if c.frames[fn] == nil then
						c.count += 1
						total += 1
					end
					c.frames[fn] = path
					added = true
				end
			end
			clock += 1
			c.used = clock
			evict()
			if added then
				on_added()
			end
		end)
	end

	-- Forgets `abs` and deletes its folder.
	function cache.drop(abs: string)
		local v = videos[abs]
		if not v then
			return
		end
		videos[abs] = nil
		for _, c in v.chunks do
			total -= c.count
		end
		if v.dir then
			drop_files(v.dir :: string)
		end
	end

	-- Forgets every video and deletes their folders (a new board).
	function cache.clear()
		local all = {}
		for abs in videos do
			table.insert(all, abs)
		end
		for _, abs in all do
			cache.drop(abs)
		end
		total = 0
	end

	return cache
end
