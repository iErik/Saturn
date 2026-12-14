--!strict
-- Deleting the session directories a Pinboard window leaves behind when it
-- switches boards, required by pinboard.luau, which hands it the helper's path.
--
-- board.py makes a session directory for every board a window opens, marked
-- as this window's; `drop-session` deletes one only if that mark says it is
-- this window's, so a PINBOARD_BOARD_DIR, autosave/ or another window's
-- session is never touched. When the window ends, board.py's reaper deletes
-- whatever is left (the current board's session included), and the next start
-- prunes what a window that couldn't be reaped left.
--
-- A session stops being needed the moment the window shows another board: its
-- videos are closed and its undo history cleared (apply_board_state), and
-- nothing can bring that board back but opening its .pin again. The one thing
-- that may still read it is a save of it to a .pin; `reading`/`done_reading`
-- hold it until that is written, so a board saved just before switching is
-- never lost.

return function(helper: string)
	local readers: { [string]: number } = {}
	local retired: { [string]: boolean } = {}

	local function drop(dir: string)
		run("python3", { helper, "drop-session", dir }, nil, { output = false })
	end

	local sessions = {}

	-- The window no longer shows the board in `dir`: delete it once nothing
	-- reads it.
	function sessions.retire(dir: string)
		if dir == "" then
			return
		end
		if (readers[dir] or 0) > 0 then
			retired[dir] = true
		else
			drop(dir)
		end
	end

	function sessions.reading(dir: string)
		if dir ~= "" then
			readers[dir] = (readers[dir] or 0) + 1
		end
	end

	function sessions.done_reading(dir: string)
		local n = (readers[dir] or 0) - 1
		if n > 0 then
			readers[dir] = n
			return
		end
		readers[dir] = nil
		if retired[dir] then
			retired[dir] = nil
			drop(dir)
		end
	end

	return sessions
end
