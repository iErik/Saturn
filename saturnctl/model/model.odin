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
	refresh_rate: f64, // Hz; 0 when unknown
	is_focused:   bool,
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
