#!/bin/sh
# Launches the Saturn Screenshot tool (shells/pleamar/snap.plm) detached from
# the Pleamar Shell.
#
# Usage:
#   snap.sh [OUTPUT] [DELAY_MS]
#
# OUTPUT:   Wayland Output name to capture & open the overlay on (optional;
#           defaults to the focused Output from saturnctl).
# DELAY_MS: Wait before taking the screenshot so a closing Toolbar/popover
#           disappears first (optional; default 0).
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
scene="$script_dir/../snap.plm"

if [ ! -f "$scene" ]; then
	echo "snap scene not found: $scene" >&2
	exit 1
fi

output="${1:-}"
delay_ms="${2:-0}"

# Close any previous stuck Snap overlay before opening a new one.
pleamar --say saturn-snap quit >/dev/null 2>&1 || true

if [ "$delay_ms" -gt 0 ] 2>/dev/null; then
	now_ms=$(date +%s%3N)
	export SNAP_NOT_BEFORE=$((now_ms + delay_ms))
fi

if [ -n "$output" ]; then
	export SNAP_OUTPUT="$output"
	if command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope --quiet true 2>/dev/null; then
		setsid -f systemd-run --user --scope --quiet -- pleamar --scene "$scene" --answer-as saturn-snap --screen "$output" --no-hud >/dev/null 2>&1 < /dev/null
	else
		setsid -f pleamar --scene "$scene" --answer-as saturn-snap --screen "$output" --no-hud >/dev/null 2>&1 < /dev/null
	fi
else
	if command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope --quiet true 2>/dev/null; then
		setsid -f systemd-run --user --scope --quiet -- pleamar --scene "$scene" --answer-as saturn-snap --no-hud >/dev/null 2>&1 < /dev/null
	else
		setsid -f pleamar --scene "$scene" --answer-as saturn-snap --no-hud >/dev/null 2>&1 < /dev/null
	fi
fi
