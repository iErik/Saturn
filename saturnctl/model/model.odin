// Package model defines the Compositor Model: Saturn's compositor-neutral view
// of the desktop. Field names are the JSON names on the wire, so renaming a
// field is a protocol change.
package model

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
