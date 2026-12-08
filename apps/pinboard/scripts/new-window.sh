#!/bin/sh
# Launches a new independent Pinboard window with a fresh empty board
# directory so it never overwrites the main autosave board.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
scene="$script_dir/../pinboard.plm"

if [ ! -f "$scene" ]; then
	echo "pinboard scene not found: $scene" >&2
	exit 1
fi

board_dir=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/pinboard-window-XXXXXX")

if command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope --quiet true 2>/dev/null; then
	setsid -f systemd-run --user --scope --quiet --setenv="PINBOARD_BOARD_DIR=$board_dir" -- pleamar --scene "$scene" --no-hud >/dev/null 2>&1 < /dev/null
else
	PINBOARD_BOARD_DIR="$board_dir" setsid -f pleamar --scene "$scene" --no-hud >/dev/null 2>&1 < /dev/null
fi
