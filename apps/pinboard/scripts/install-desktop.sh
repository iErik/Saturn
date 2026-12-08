#!/bin/sh
# Installs Pinboard's .desktop entry and .pin MIME type association into
# $XDG_DATA_HOME (defaulting to ~/.local/share) so file managers open .pin
# files in a new Pinboard window on double-click.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"

apps_dir="$data_home/applications"
mime_dir="$data_home/mime/packages"
mkdir -p "$apps_dir" "$mime_dir"

desktop_file="$apps_dir/saturn.pinboard.desktop"
cat > "$desktop_file" <<EOF
[Desktop Entry]
Type=Application
Name=Pinboard
Comment=Infinite-canvas reference image board
Exec=$app_dir/scripts/open.sh %f
Icon=$app_dir/icons/saturn.pinboard.svg
Terminal=false
Categories=Graphics;Utility;
MimeType=application/x-pinboard;
StartupWMClass=saturn.pinboard
EOF

cp "$app_dir/desktop/saturn-pinboard-mime.xml" "$mime_dir/saturn-pinboard.xml"

if command -v update-mime-database >/dev/null 2>&1; then
	update-mime-database "$data_home/mime"
fi
if command -v update-desktop-database >/dev/null 2>&1; then
	update-desktop-database "$apps_dir"
fi
if command -v xdg-mime >/dev/null 2>&1; then
	xdg-mime default saturn.pinboard.desktop application/x-pinboard
fi

printf 'Installed %s and registered *.pin (application/x-pinboard)\n' "$desktop_file"
