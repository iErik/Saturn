#!/bin/sh
# Launches Pinboard, optionally opening a .pin file in a new independent window
# (used by saturn.pinboard.desktop when double-clicking a .pin file in a file
# manager, or directly from a terminal: `apps/pinboard/scripts/open.sh foo.pin`).
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
scene="$script_dir/../pinboard.plm"

if [ ! -f "$scene" ]; then
	echo "pinboard scene not found: $scene" >&2
	exit 1
fi

if [ "${1:-}" != "" ]; then
	target="$1"
	# Strip file:// prefix if passed by a launcher/portal.
	case "$target" in
	file://*)
		target=$(python3 -c 'import sys, urllib.parse; p = urllib.parse.urlparse(sys.argv[1]); print(urllib.parse.unquote(p.path))' "$target")
		;;
	esac
	target=$(python3 -c 'import os, sys; print(os.path.abspath(os.path.expanduser(sys.argv[1])))' "$target")
	export PINBOARD_OPEN_FILE="$target"
fi

exec pleamar --scene "$scene" --no-hud
