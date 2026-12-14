#!/bin/sh
# Launches a new independent Pinboard window with a blank board. Like any
# start without a board, it gets a session directory of its own from board.py
# (deleted when it ends), so it never shares this window's board or opens the
# .pin this window was started with.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
scene="$script_dir/../pinboard.plm"

if [ ! -f "$scene" ]; then
	echo "pinboard scene not found: $scene" >&2
	exit 1
fi

unset PINBOARD_BOARD_DIR PINBOARD_OPEN_FILE

if command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope --quiet true 2>/dev/null; then
	setsid -f systemd-run --user --scope --quiet -- pleamar --scene "$scene" --no-hud >/dev/null 2>&1 < /dev/null
else
	setsid -f pleamar --scene "$scene" --no-hud >/dev/null 2>&1 < /dev/null
fi
