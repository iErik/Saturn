// Package hyprland is the Compositor Backend for Hyprland. Requests go to
// <instance>/.socket.sock, one command per connection, with the reply read
// until EOF. Events arrive on <instance>/.socket2.sock as "name>>data" lines.
package hyprland

import "core:encoding/json"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

import "../../jsonx"
import "../../model"
import "../../protocol"
import "../../unixsock"

REQUEST_TIMEOUT_MS :: 2000

Hyprland :: struct {
	dir:       string, // instance directory: $XDG_RUNTIME_DIR/hypr/<signature>
	event_fd:  linux.Fd,
	event_buf: [dynamic]u8,
}

create :: proc(instance_dir: string) -> ^Hyprland {
	h := new(Hyprland)
	h.dir = strings.clone(instance_dir)
	h.event_fd = -1
	return h
}

destroy :: proc(h: ^Hyprland) {
	if h.event_fd >= 0 {
		linux.close(h.event_fd)
	}
	delete(h.event_buf)
	delete(h.dir)
	free(h)
}

// request sends one command (e.g. "j/clients" or "dispatch ...") and returns
// the raw reply.
request :: proc(h: ^Hyprland, command: string, allocator := context.allocator) -> (string, Maybe(protocol.Error)) {
	path := strings.concatenate({h.dir, "/.socket.sock"}, context.temp_allocator)
	fd, cerr := unixsock.connect(path, REQUEST_TIMEOUT_MS)
	if cerr != .NONE {
		return "", protocol.make_error(.Compositor_Error, "cannot connect to the Hyprland socket")
	}
	defer linux.close(fd)
	if werr := unixsock.write_all(fd, transmute([]u8)command); werr != .NONE {
		return "", protocol.make_error(.Compositor_Error, "cannot write to the Hyprland socket")
	}
	data, rerr := unixsock.read_until_eof(fd, allocator)
	if rerr != .NONE {
		return "", protocol.make_error(.Compositor_Error, "no reply from Hyprland")
	}
	return string(data), nil
}

@(private)
request_json :: proc(h: ^Hyprland, command: string, allocator := context.allocator) -> (json.Value, Maybe(protocol.Error)) {
	text, err := request(h, command, allocator)
	if err != nil {
		return nil, err
	}
	v, perr := jsonx.parse(text, allocator)
	if perr != nil {
		return nil, protocol.make_error(.Compositor_Error, "Hyprland sent invalid JSON")
	}
	return v, nil
}

refresh :: proc(h: ^Hyprland, allocator := context.allocator) -> (state: model.Compositor_State, err: Maybe(protocol.Error)) {
	monitors := request_json(h, "j/monitors", allocator) or_return
	workspaces := request_json(h, "j/workspaces", allocator) or_return
	clients := request_json(h, "j/clients", allocator) or_return
	active := request_json(h, "j/activewindow", allocator) or_return

	state.outputs = parse_monitors(monitors, allocator)
	state.workspaces = parse_workspaces(workspaces, monitors, allocator)
	state.focused_window_id = strings.clone(jsonx.get_string(active, "address"), allocator)
	state.windows = parse_clients(clients, state.focused_window_id, allocator)
	return state, nil
}

version :: proc(h: ^Hyprland, allocator := context.allocator) -> string {
	v, err := request_json(h, "j/version", context.temp_allocator)
	if err != nil {
		return ""
	}
	tag := jsonx.get_string(v, "tag")
	if tag == "" {
		tag = jsonx.get_string(v, "version")
	}
	return strings.clone(tag, allocator)
}

start_events :: proc(h: ^Hyprland) -> Maybe(protocol.Error) {
	path := strings.concatenate({h.dir, "/.socket2.sock"}, context.temp_allocator)
	fd, cerr := unixsock.connect(path)
	if cerr != .NONE {
		return protocol.make_error(.Compositor_Error, "cannot connect to the Hyprland event socket")
	}
	unixsock.set_nonblocking(fd)
	h.event_fd = fd
	return nil
}

event_fd :: proc(h: ^Hyprland) -> linux.Fd {
	return h.event_fd
}

// on_readable drains the event socket. dirty means the Compositor Model may
// have changed; alive is false once Hyprland closed the connection.
on_readable :: proc(h: ^Hyprland) -> (dirty: bool, alive: bool) {
	chunk: [8192]u8
	for {
		r, err := linux.read(h.event_fd, chunk[:])
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			break
		}
		if err != .NONE || r == 0 {
			return dirty, false
		}
		append(&h.event_buf, ..chunk[:r])
	}
	start := 0
	for i in 0 ..< len(h.event_buf) {
		if h.event_buf[i] == '\n' {
			if event_is_relevant(event_name(string(h.event_buf[start:i]))) {
				dirty = true
			}
			start = i + 1
		}
	}
	remove_range(&h.event_buf, 0, start)
	return dirty, true
}

focus_window :: proc(h: ^Hyprland, id: string) -> Maybe(protocol.Error) {
	if !is_address(id) {
		return protocol.make_error(.Invalid_Params, "Hyprland window ids are addresses like 0x55d1c0de")
	}
	return dispatch(h, "focuswindow address:", id)
}

close_window :: proc(h: ^Hyprland, id: string) -> Maybe(protocol.Error) {
	if !is_address(id) {
		return protocol.make_error(.Invalid_Params, "Hyprland window ids are addresses like 0x55d1c0de")
	}
	return dispatch(h, "closewindow address:", id)
}

activate_workspace :: proc(h: ^Hyprland, id: string) -> Maybe(protocol.Error) {
	n, ok := strconv.parse_i64(id)
	if !ok {
		return protocol.make_error(.Invalid_Params, "Hyprland workspace ids are numbers")
	}
	if n <= 0 {
		return protocol.make_error(.Not_Supported, "activating special workspaces is not supported yet")
	}
	return dispatch(h, "workspace ", id)
}

@(private)
dispatch :: proc(h: ^Hyprland, command, arg: string) -> Maybe(protocol.Error) {
	cmd := strings.concatenate({"dispatch ", command, arg}, context.temp_allocator)
	reply, err := request(h, cmd, context.temp_allocator)
	if err != nil {
		return err
	}
	reply = strings.trim_space(reply)
	if reply != "ok" {
		return protocol.make_error(.Compositor_Error, reply)
	}
	return nil
}

// is_address checks for a hex window address. Ids are spliced into Hyprland
// commands, so anything else is rejected.
is_address :: proc(s: string) -> bool {
	if len(s) < 3 || !strings.has_prefix(s, "0x") {
		return false
	}
	for c in s[2:] {
		switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

// event_name returns the name of an event line such as "openwindow>>...".
event_name :: proc(line: string) -> string {
	i := strings.index(line, ">>")
	if i < 0 {
		return ""
	}
	return line[:i]
}

event_is_relevant :: proc(name: string) -> bool {
	switch name {
	case "workspace", "workspacev2",
	     "focusedmon", "focusedmonv2",
	     "activewindow", "activewindowv2",
	     "openwindow", "closewindow",
	     "movewindow", "movewindowv2",
	     "windowtitle", "windowtitlev2",
	     "createworkspace", "createworkspacev2",
	     "destroyworkspace", "destroyworkspacev2",
	     "moveworkspace", "moveworkspacev2",
	     "renameworkspace",
	     "activespecial", "activespecialv2",
	     "monitoradded", "monitoraddedv2",
	     "monitorremoved", "monitorremovedv2",
	     "changefloatingmode", "fullscreen",
	     "urgent", "configreloaded":
		return true
	}
	return false
}

// parse_monitors translates j/monitors. Hyprland reports physical pixels, so
// sizes are divided by the scale (and swapped for rotated transforms) to get
// logical sizes. Sorted by position.
parse_monitors :: proc(v: json.Value, allocator := context.allocator) -> []model.Output {
	arr, _ := v.(json.Array)
	outputs := make([dynamic]model.Output, 0, len(arr), allocator)
	for m in arr {
		if jsonx.get_bool(m, "disabled") {
			continue
		}
		scale := jsonx.get_f64(m, "scale", 1)
		if scale <= 0 {
			scale = 1
		}
		width := i64(math.round(f64(jsonx.get_int(m, "width")) / scale))
		height := i64(math.round(f64(jsonx.get_int(m, "height")) / scale))
		if jsonx.get_int(m, "transform") % 2 == 1 {
			width, height = height, width
		}
		append(&outputs, model.Output{
			name         = strings.clone(jsonx.get_string(m, "name"), allocator),
			description  = strings.clone(jsonx.get_string(m, "description"), allocator),
			x            = jsonx.get_int(m, "x"),
			y            = jsonx.get_int(m, "y"),
			width        = width,
			height       = height,
			scale        = scale,
			refresh_rate = jsonx.get_f64(m, "refreshRate"),
			is_focused   = jsonx.get_bool(m, "focused"),
		})
	}
	slice.sort_by(outputs[:], proc(a, b: model.Output) -> bool {
		if a.x != b.x { return a.x < b.x }
		if a.y != b.y { return a.y < b.y }
		return a.name < b.name
	})
	return outputs[:]
}

// parse_workspaces translates j/workspaces. Which workspaces are visible and
// focused comes from j/monitors. Sorted by Output, then by id.
parse_workspaces :: proc(v: json.Value, monitors: json.Value, allocator := context.allocator) -> []model.Workspace {
	mons, _ := monitors.(json.Array)
	arr, _ := v.(json.Array)
	workspaces := make([dynamic]model.Workspace, 0, len(arr), allocator)
	for w in arr {
		num := jsonx.get_int(w, "id")
		id, ok := jsonx.get_id(w, "id", allocator)
		if !ok {
			continue
		}
		ws := model.Workspace{
			id     = id,
			index  = num if num > 0 else 0,
			name   = strings.clone(jsonx.get_string(w, "name"), allocator),
			output = strings.clone(jsonx.get_string(w, "monitor"), allocator),
		}
		for m in mons {
			active := jsonx.get_int(jsonx.get(m, "activeWorkspace") or_else nil, "id", min(i64))
			special := jsonx.get_int(jsonx.get(m, "specialWorkspace") or_else nil, "id", min(i64))
			if num == active || (num < 0 && num == special) {
				ws.is_active = true
				if jsonx.get_bool(m, "focused") && num == active {
					ws.is_focused = true
				}
			}
		}
		append(&workspaces, ws)
	}
	slice.sort_by(workspaces[:], proc(a, b: model.Workspace) -> bool {
		if a.output != b.output { return a.output < b.output }
		if a.index != b.index { return a.index < b.index }
		return a.name < b.name
	})
	return workspaces[:]
}

// parse_clients translates j/clients, leaving out unmapped clients.
parse_clients :: proc(v: json.Value, focused_address: string, allocator := context.allocator) -> []model.Window {
	arr, _ := v.(json.Array)
	windows := make([dynamic]model.Window, 0, len(arr), allocator)
	for c in arr {
		if !jsonx.get_bool(c, "mapped", true) {
			continue
		}
		address := jsonx.get_string(c, "address")
		if address == "" {
			continue
		}
		workspace_id := ""
		if ws, has_ws := jsonx.get(c, "workspace"); has_ws {
			if jsonx.get_int(ws, "id", -1) != -1 {
				workspace_id, _ = jsonx.get_id(ws, "id", allocator)
			}
		}
		append(&windows, model.Window{
			id            = strings.clone(address, allocator),
			title         = strings.clone(jsonx.get_string(c, "title"), allocator),
			app_id        = strings.clone(jsonx.get_string(c, "class"), allocator),
			workspace_id  = workspace_id,
			pid           = max(jsonx.get_int(c, "pid"), 0),
			is_focused    = address == focused_address,
			is_floating   = jsonx.get_bool(c, "floating"),
			is_fullscreen = jsonx.get_bool(c, "fullscreen"),
		})
	}
	return windows[:]
}
