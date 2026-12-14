// Package model defines the Compositor Model: Saturn's compositor-neutral view
// of the desktop. Field names are the JSON names on the wire, so renaming a
// field is a protocol change.
package model

import "core:strings"

Compositor_Kind :: enum {
	None,
	Niri,
	Hyprland,
}

kind_name :: proc(kind: Compositor_Kind) -> string {
	switch kind {
	case .None:     return "none"
	case .Niri:     return "niri"
	case .Hyprland: return "hyprland"
	}
	return "none"
}

kind_from_name :: proc(name: string) -> (Compositor_Kind, bool) {
	switch name {
	case "none":     return .None, true
	case "niri":     return .Niri, true
	case "hyprland": return .Hyprland, true
	}
	return .None, false
}

// Output_Mode is one physical resolution + refresh rate offered by an Output.
Output_Mode :: struct {
	width:        i64,
	height:       i64,
	refresh_rate: f64, // Hz
	is_preferred: bool,
	is_current:   bool,
}

// Output is a physical or virtual display. Position and size are in the
// compositor's logical (scaled) coordinate space.
Output :: struct {
	name:         string,
	description:  string,
	x:            i64,
	y:            i64,
	width:        i64,
	height:       i64,
	scale:        f64,
	refresh_rate: f64,           // Hz; 0 when unknown
	transform:    string,        // "normal", "90", "180", "270", "flipped", ...
	is_focused:   bool,
	is_primary:   bool,
	modes:        []Output_Mode,
}

// Workspace is a group of Windows the user switches between. Ids are opaque
// strings and are only unique within one Compositor session.
Workspace :: struct {
	id:         string,
	index:      i64,    // position on its Output, 1-based; 0 when the compositor has none
	name:       string, // "" when unnamed
	output:     string, // name of the Output it is on; "" when unknown
	is_active:  bool,   // visible on its Output
	is_focused: bool,   // the active Workspace of the focused Output
	is_urgent:  bool,
}

// Window is a top-level application surface. Ids are opaque strings.
Window :: struct {
	id:            string,
	title:         string,
	app_id:        string,
	workspace_id:  string, // "" when the Window is on no Workspace
	pid:           i64,    // 0 when unknown
	is_focused:    bool,
	is_floating:   bool,
	is_fullscreen: bool,
	is_urgent:     bool,
	// The Window's place in a scrolling layout (niri), both from 1: its
	// column on the Workspace, left to right, and its place in that column,
	// top to bottom. 0 when the Compositor has no columns, or the Window is
	// floating or on no Workspace.
	column:        i64,
	row:           i64,
	// Output-local logical geometry when the Compositor reports exact placement
	// on the Output: Hyprland reports it for every Window (translated from
	// global coordinates), and niri reports it for floating Windows
	// (`tile_pos_in_workspace_view` + `tile_size`). When `has_geometry` is
	// false (niri tiled Windows), `width` and `height` still carry `tile_size`
	// when known.
	has_geometry:  bool,
	x:             i64,
	y:             i64,
	width:         i64,
	height:        i64,
}

Compositor_State :: struct {
	outputs:           []Output,
	workspaces:        []Workspace,
	windows:           []Window,
	focused_window_id: string, // "" when no Window is focused
}

// Compositor_Appearance holds compositor-level visual overrides requested by
// a Shell's Settings. Negative integers and empty strings leave a setting
// untouched.
Compositor_Appearance :: struct {
	gaps:          i64,    // -1 when unset
	corner_radius: i64,    // -1 when unset
	border_size:     i64,    // -1 when unset
	border_color:    string, // "#rrggbb" or ""
	cursor_theme:    string, // "" when unset
	cursor_size:     i64,    // -1 when unset
	blur_enabled:    i64,    // -1 when unset, 0 off, 1 on
	blur_passes:     i64,    // -1 when unset, 1..8
	blur_offset:     f64,    // < 0 when unset, 0.0..20.0
	blur_noise:      f64,    // < 0 when unset, 0.0..1.0
	blur_saturation: f64,    // < 0 when unset, 0.0..2.0
}

// Compositor_Appearance_Result reports where compositor appearance overrides
// were persisted and whether the user's main compositor config includes them.
Compositor_Appearance_Result :: struct {
	config_file: string,
	included:    bool,
}

// Output_Config describes desired settings for one Output in `outputs.configure`.
Output_Config :: struct {
	name:         string,
	has_pos:      bool,
	x:            i64,
	y:            i64,
	has_mode:     bool,
	width:        i64,
	height:       i64,
	refresh_rate: f64,
	scale:        f64,    // <= 0 when unset
	transform:    string, // "" when unset; "normal" | "90" | "180" | "270" | "flipped" | ...
	is_primary:   bool,
}

Outputs_Configure_Result :: struct {
	config_file: string,
	included:    bool,
}

// Bind is one key binding of the Compositor: from the user's own config, or
// from Saturn's bindings file (`binds.set`).
Bind :: struct {
	// The keys, compositor-neutral: modifiers first, in the order Super,
	// Ctrl, Alt, Shift, ISO_Level3_Shift, ISO_Level5_Shift, then the key
	// (an xkb keysym name, a single letter in upper case, or one of
	// WheelScrollUp|Down|Left|Right, MouseLeft|Right|Middle|Back|Forward),
	// joined by "+": "Super+Shift+Q".
	keys:     string,
	// What it does, and its options, in the Compositor's own words. Opaque to
	// a Shell: it hands them back unchanged to bind other keys to the same
	// thing.
	action:   string,
	options:  string,
	// The program and arguments it runs, when it runs one; else empty.
	command:  []string,
	title:    string, // its name in the config, "" when it has none
	name:     string, // a readable name: title, or one made from the action
	// apps | media | windows | workspaces | monitors | screenshots | system
	category: string,
	source:   string, // "user" or "saturn"
	file:     string, // the file it is in; "" when the Compositor doesn't say
	// false when the Compositor doesn't use it: another binding of the same
	// keys wins, or Saturn's file isn't loaded.
	active:   bool,
}

Modifier :: enum {
	Super,
	Ctrl,
	Alt,
	Shift,
	ISO_Level3_Shift,
	ISO_Level5_Shift,
}

Modifiers :: bit_set[Modifier]

MODIFIER_NAMES := [Modifier]string{
	.Super            = "Super",
	.Ctrl             = "Ctrl",
	.Alt              = "Alt",
	.Shift            = "Shift",
	.ISO_Level3_Shift = "ISO_Level3_Shift",
	.ISO_Level5_Shift = "ISO_Level5_Shift",
}

// keys_string writes keys in Bind's form; a single letter goes in upper case.
keys_string :: proc(mods: Modifiers, key: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for m in Modifier {
		if m in mods {
			strings.write_string(&b, MODIFIER_NAMES[m])
			strings.write_byte(&b, '+')
		}
	}
	if len(key) == 1 && key[0] >= 'a' && key[0] <= 'z' {
		strings.write_byte(&b, key[0] - 'a' + 'A')
	} else {
		strings.write_string(&b, key)
	}
	return strings.to_string(b)
}

// keys_parse reads keys in Bind's form (modifier names in any case). The key
// must be a plain name: letters, digits and `_`.
keys_parse :: proc(keys: string) -> (mods: Modifiers, key: string, ok: bool) {
	parts := strings.split(keys, "+", context.temp_allocator)
	if len(parts) == 0 {
		return {}, "", false
	}
	for p in parts[:len(parts) - 1] {
		found := false
		for m in Modifier {
			if strings.equal_fold(p, MODIFIER_NAMES[m]) {
				mods += {m}
				found = true
			}
		}
		if !found {
			return {}, "", false
		}
	}
	key = parts[len(parts) - 1]
	if key == "" {
		return {}, "", false
	}
	for c in key {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		case:
			return {}, "", false
		}
	}
	return mods, key, true
}

// Binds_List is the result of `binds.list` and `binds.set`.
Binds_List :: struct {
	config_file:  string, // Saturn's bindings file
	main_config:  string, // the user's main config, which should include it
	// "last": Saturn's file is loaded after every other binding; "early":
	// loaded, but bindings come after it and win over it; "missing".
	include:      string,
	include_line: string, // the line that loads it, to add to main_config
	mod_key:      string, // the key the Compositor's "Mod" stands for
	binds:        []Bind,
}

// Bind_Spec is one binding of Saturn's file, as `binds.set` takes it: keys
// in Bind's form, and either a command to run or a Bind's action and options
// handed back.
Bind_Spec :: struct {
	keys:    string,
	title:   string,
	command: []string,
	action:  string,
	options: string,
}

// focused_window returns the Focused Window, if there is one.
focused_window :: proc(state: Compositor_State) -> (Window, bool) {
	if state.focused_window_id == "" {
		return {}, false
	}
	for w in state.windows {
		if w.id == state.focused_window_id {
			return w, true
		}
	}
	return {}, false
}
