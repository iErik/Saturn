#!/bin/sh
# The colour picker's reading of a pixel (picker.luau), so the scene's
# permissions can name this file instead of a whole shell:
#   color.sh pixel OUTPUT X Y WIDTH
# prints the red, green and blue (0 to 255) of the pixel at X, Y of the
# monitor OUTPUT, in logical pixels of a monitor WIDTH wide (0: as wide as
# its screenshot, scale 1).
#   color.sh snap ID OUTPUT [OUTPUT ...]
# snapshots each OUTPUT to a private tmpfs PPM for fast, overlay-free hover
# readings under session ID.
#   color.sh read ID OUTPUT X Y WIDTH
# reads one pixel directly from session ID's PPM snapshot for OUTPUT.
#   color.sh clean [ID]
# removes session ID's snapshot directory (or all stale snapshot directories).
#   color.sh point X Y
# prints the pixel at X, Y of the whole desktop (logical pixels).
set -eu

base="${XDG_RUNTIME_DIR:-/tmp}/saturn-picker"

valid_name() {
	case "$1" in
	''|*/*|.*) return 1 ;;
	esac
	return 0
}

ppm_meta() {
	head -c 256 "$1" | LC_ALL=C awk '
		BEGIN { RS = "\n"; n = 0; off = 0 }
		{
			line = $0
			len = length(line) + 1
			if (substr(line, 1, 1) == "#") { off += len; next }
			sub(/#.*/, "", line)
			m = split(line, a, /[ \t\r]+/)
			for (i = 1; i <= m; i++) {
				if (a[i] == "") continue
				tok[++n] = a[i]
			}
			off += len
			if (n >= 4) {
				if (tok[1] == "P6" && tok[4] == "255" && tok[2] + 0 > 0 && tok[3] + 0 > 0) {
					print tok[2], tok[3], off
				}
				exit
			}
		}
	'
}

ppm_read_pixel() {
	ppm=$1 iw=$2 ih=$3 hdr=$4 x=$5 y=$6 w=$7
	if [ "$w" -gt 0 ]; then
		x=$((x * iw / w))
		y=$((y * iw / w))
	fi
	[ "$x" -lt 0 ] && x=0
	[ "$x" -ge "$iw" ] && x=$((iw - 1))
	[ "$y" -lt 0 ] && y=0
	[ "$y" -ge "$ih" ] && y=$((ih - 1))
	off=$((hdr + (y * iw + x) * 3))
	# shellcheck disable=SC2046
	set -- $(dd if="$ppm" bs=1 skip="$off" count=3 2>/dev/null | od -An -tu1)
	[ "$#" -eq 3 ] || return 1
	printf '%d %d %d\n' "$1" "$2" "$3"
}

case "${1:-}" in
pixel)
	mkdir -p -m 700 "$base"
	# A file of its own (two picks can overlap), removed however this ends.
	shot=$(mktemp "$base/shot.XXXXXX")
	trap 'rm -f "$shot"' EXIT
	trap 'exit 1' HUP INT TERM
	grim -o "$2" -t ppm "$shot"
	meta=$(ppm_meta "$shot")
	if [ -n "$meta" ]; then
		# shellcheck disable=SC2086
		set -- "$shot" $meta "$3" "$4" "$5"
		ppm_read_pixel "$1" "$2" "$3" "$4" "$5" "$6" "$7"
	else
		iw=$(magick identify -format %w "ppm:$shot")
		if [ "$5" -gt 0 ]; then
			x=$(($3 * iw / $5))
			y=$(($4 * iw / $5))
		else
			x=$3
			y=$4
		fi
		magick "ppm:$shot" -crop "1x1+$x+$y" +repage -format "%[fx:round(255*r)] %[fx:round(255*g)] %[fx:round(255*b)]\n" info:
	fi
	;;
snap)
	id=${2:-}
	valid_name "$id" || exit 2
	shift 2
	dir="$base/snap-$id"
	mkdir -p -m 700 "$dir"
	pids=""
	for out in "$@"; do
		valid_name "$out" || continue
		(
			tmp="$dir/$out.ppm.tmp"
			if grim -o "$out" -t ppm "$tmp" 2>/dev/null; then
				meta=$(ppm_meta "$tmp")
				if [ -n "$meta" ]; then
					mv -f "$tmp" "$dir/$out.ppm"
					printf '%s\n' "$meta" > "$dir/$out.meta"
				else
					rm -f "$tmp"
				fi
			else
				rm -f "$tmp"
			fi
		) &
		pids="$pids $!"
	done
	for pid in $pids; do
		wait "$pid" || true
	done
	;;
read)
	id=${2:-} out=${3:-} x=${4:-0} y=${5:-0} w=${6:-0}
	valid_name "$id" && valid_name "$out" || exit 2
	dir="$base/snap-$id"
	ppm="$dir/$out.ppm"
	meta="$dir/$out.meta"
	[ -r "$ppm" ] && [ -r "$meta" ] || exit 1
	read -r iw ih hdr < "$meta"
	ppm_read_pixel "$ppm" "$iw" "$ih" "$hdr" "$x" "$y" "$w"
	;;
clean)
	if [ -n "${2:-}" ]; then
		valid_name "$2" || exit 2
		rm -rf "$base/snap-$2"
	else
		rm -rf "$base"/snap-*
	fi
	;;
point)
	grim -g "$2,$3 1x1" -t ppm - | magick ppm:- -format "%[fx:round(255*r)] %[fx:round(255*g)] %[fx:round(255*b)]\n" info:
	;;
*)
	echo "usage: color.sh pixel OUTPUT X Y WIDTH | snap ID OUTPUT... | read ID OUTPUT X Y WIDTH | clean [ID] | point X Y" >&2
	exit 2
	;;
esac
