#!/bin/sh
# Launches Pinboard (apps/pinboard/pinboard.plm) detached from the Pleamar
# Shell so reloading or stopping the Shell leaves Pinboard running.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
scene="$script_dir/../../../apps/pinboard/pinboard.plm"

if [ ! -f "$scene" ]; then
	echo "pinboard scene not found: $scene" >&2
	exit 1
fi

if command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope --quiet true 2>/dev/null; then
	setsid -f systemd-run --user --scope --quiet -- pleamar --scene "$scene" --no-hud >/dev/null 2>&1 < /dev/null
else
	setsid -f pleamar --scene "$scene" --no-hud >/dev/null 2>&1 < /dev/null
fi
