#!/bin/sh
# The clipboard tool's two jobs that need a pipe or a file (saturn.luau), so
# the scene's permissions can name this file instead of a whole shell:
#   clip.sh copy ID          copies history entry ID back to the clipboard
#   clip.sh thumb ID EXT     writes entry ID (a picture) to a private file,
#                            once, and prints its path
#   clip.sh wipe             clears the whole history and the thumbnails
set -eu
case "${1:-}" in
copy)
	cliphist decode "$2" | wl-copy
	;;
thumb)
	dir="${XDG_RUNTIME_DIR:-/tmp}/saturn-clipboard"
	mkdir -p -m 700 "$dir"
	out="$dir/$2.$3"
	if [ ! -s "$out" ]; then
		# Written beside it and moved into place, so a half-written
		# thumbnail is never shown; removed if the decode fails.
		part=$(mktemp "$dir/.$2.$3.XXXXXX")
		trap 'rm -f "$part"' EXIT
		trap 'exit 1' HUP INT TERM
		cliphist decode "$2" > "$part"
		mv "$part" "$out"
		part=
	fi
	printf '%s\n' "$out"
	;;
wipe)
	cliphist wipe
	rm -rf "${XDG_RUNTIME_DIR:-/tmp}/saturn-clipboard"
	;;
*)
	echo "usage: clip.sh copy ID | thumb ID EXT | wipe" >&2
	exit 2
	;;
esac
