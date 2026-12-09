#!/bin/sh
# Launches Saturn Settings (shells/pleamar/settings.plm) detached from the
# Pleamar Shell so reloading or stopping the Shell leaves Settings running.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
scene="$script_dir/../settings.plm"

if [ ! -f "$scene" ]; then
	echo "settings scene not found: $scene" >&2
	exit 1
fi

if command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope --quiet true 2>/dev/null; then
	setsid -f systemd-run --user --scope --quiet -- pleamar --scene "$scene" --answer-as saturn-settings --no-hud >/dev/null 2>&1 < /dev/null
else
	setsid -f pleamar --scene "$scene" --answer-as saturn-settings --no-hud >/dev/null 2>&1 < /dev/null
fi
