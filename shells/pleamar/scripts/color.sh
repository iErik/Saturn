#!/bin/sh
# The colour picker's reading of a pixel (picker.luau), so the scene's
# permissions can name this file instead of a whole shell:
#   color.sh pixel OUTPUT X Y WIDTH
# prints the red, green and blue (0 to 255) of the pixel at X, Y of the
# monitor OUTPUT, in logical pixels of a monitor WIDTH wide (0: as wide as
# its screenshot, scale 1).
#   color.sh point X Y
# prints the same for the pixel at X, Y of the whole desktop (logical
# pixels, as saturnctl places the Outputs): one pixel, so it is quick
# enough to follow the pointer.
set -eu
case "${1:-}" in
pixel)
	dir="${XDG_RUNTIME_DIR:-/tmp}/saturn-picker"
	mkdir -p -m 700 "$dir"
	# A file of its own (two picks can overlap), removed however this ends.
	# mktemp names it without .ppm, so magick is told the format.
	shot=$(mktemp "$dir/shot.XXXXXX")
	trap 'rm -f "$shot"' EXIT
	trap 'exit 1' HUP INT TERM
	grim -o "$2" -t ppm "$shot"
	iw=$(magick identify -format %w "ppm:$shot")
	if [ "$5" -gt 0 ]; then
		x=$(($3 * iw / $5))
		y=$(($4 * iw / $5))
	else
		x=$3
		y=$4
	fi
	magick "ppm:$shot" -crop "1x1+$x+$y" +repage -format "%[fx:round(255*r)] %[fx:round(255*g)] %[fx:round(255*b)]\n" info:
	;;
point)
	grim -g "$2,$3 1x1" -t ppm - | magick ppm:- -format "%[fx:round(255*r)] %[fx:round(255*g)] %[fx:round(255*b)]\n" info:
	;;
*)
	echo "usage: color.sh pixel OUTPUT X Y WIDTH | point X Y" >&2
	exit 2
	;;
esac
