// Package niri is the Compositor Backend for niri. It talks to niri's IPC
// socket ($NIRI_SOCKET): one JSON request per connection, and a separate
// long-lived connection for the event stream.
package niri

import "core:encoding/json"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

import "../../jsonx"
import "../../model"
import "../../protocol"
import "../../unixsock"

REQUEST_TIMEOUT_MS :: 2000
MAX_REPLY          :: 16 << 20

Niri :: struct {
	socket_path: string,
	event_fd:    linux.Fd, // -1 until start_events succeeds
	event_buf:   [dynamic]u8,
}

create :: proc(socket_path: string) -> ^Niri {
	n := new(Niri)
	n.socket_path = strings.clone(socket_path)
	n.event_fd = -1
	return n
}

destroy :: proc(n: ^Niri) {
	if n.event_fd >= 0 {
		linux.close(n.event_fd)
	}
	delete(n.event_buf)
	delete(n.socket_path)
	free(n)
}

// request sends one request (a JSON value, without the newline) and returns
// the payload of niri's {"Ok": ...} reply.
request :: proc(n: ^Niri, body: string, allocator := context.allocator) -> (json.Value, Maybe(protocol.Error)) {
	fd, cerr := unixsock.connect(n.socket_path, REQUEST_TIMEOUT_MS)
	if cerr != .NONE {
		return nil, protocol.make_error(.Compositor_Error, "cannot connect to the niri socket")
	}
	defer linux.close(fd)

	msg := strings.concatenate({body, "\n"}, context.temp_allocator)
	if werr := unixsock.write_all(fd, transmute([]u8)msg); werr != .NONE {
		return nil, protocol.make_error(.Compositor_Error, "cannot write to the niri socket")
	}
	line, rerr := unixsock.read_line(fd, MAX_REPLY, allocator)
	if rerr != .NONE {
		return nil, protocol.make_error(.Compositor_Error, "no reply from niri")
	}
	reply, perr := jsonx.parse(line, allocator)
	if perr != nil {
		return nil, protocol.make_error(.Compositor_Error, "niri sent invalid JSON")
	}
	if ok, found := jsonx.get(reply, "Ok"); found {
		return ok, nil
	}
	if msg_err := jsonx.get_string(reply, "Err"); msg_err != "" {
		return nil, protocol.make_error(.Compositor_Error, strings.clone(msg_err, allocator))
	}
	return nil, protocol.make_error(.Compositor_Error, "unexpected reply from niri")
}

// request_field sends a request such as "Windows" and returns the matching
// field of the reply, e.g. {"Windows": [...]} -> [...].
@(private)
request_field :: proc(n: ^Niri, name: string, allocator := context.allocator) -> (json.Value, Maybe(protocol.Error)) {
	body := strings.concatenate({`"`, name, `"`}, context.temp_allocator)
	ok, err := request(n, body, allocator)
	if err != nil {
		return nil, err
	}
	v, found := jsonx.get(ok, name)
	if !found {
		return nil, protocol.make_error(.Compositor_Error, "unexpected reply from niri")
	}
	return v, nil
}

// refresh queries the full Compositor Model. Everything it returns is
// allocated with allocator.
refresh :: proc(n: ^Niri, allocator := context.allocator) -> (state: model.Compositor_State, err: Maybe(protocol.Error)) {
	outputs := request_field(n, "Outputs", allocator) or_return
	focused := request_field(n, "FocusedOutput", allocator) or_return
	workspaces := request_field(n, "Workspaces", allocator) or_return
	windows := request_field(n, "Windows", allocator) or_return

	state.outputs = parse_outputs(outputs, jsonx.get_string(focused, "name"), allocator)
	state.workspaces = parse_workspaces(workspaces, allocator)
	state.windows, state.focused_window_id = parse_windows(windows, allocator)
	return state, nil
}

version :: proc(n: ^Niri, allocator := context.allocator) -> string {
	v, err := request_field(n, "Version", context.temp_allocator)
	if err != nil {
		return ""
	}
	s, _ := v.(json.String)
	return strings.clone(s, allocator)
}

// start_events opens the event stream connection. Its fd becomes readable
// whenever niri reports a change; call on_readable then.
start_events :: proc(n: ^Niri) -> Maybe(protocol.Error) {
	fd, cerr := unixsock.connect(n.socket_path, REQUEST_TIMEOUT_MS)
	if cerr != .NONE {
		return protocol.make_error(.Compositor_Error, "cannot connect to the niri socket")
	}
	msg := "\"EventStream\"\n"
	if werr := unixsock.write_all(fd, transmute([]u8)msg); werr != .NONE {
		linux.close(fd)
		return protocol.make_error(.Compositor_Error, "cannot start the niri event stream")
	}
	unixsock.set_nonblocking(fd)
	n.event_fd = fd
	return nil
}

event_fd :: proc(n: ^Niri) -> linux.Fd {
	return n.event_fd
}

// on_readable drains the event stream. dirty means the Compositor Model may
// have changed; alive is false once niri closed the connection.
on_readable :: proc(n: ^Niri) -> (dirty: bool, alive: bool) {
	chunk: [8192]u8
	for {
		r, err := linux.read(n.event_fd, chunk[:])
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			break
		}
		if err != .NONE || r == 0 {
			return dirty, false
		}
		append(&n.event_buf, ..chunk[:r])
	}
	start := 0
	for i in 0 ..< len(n.event_buf) {
		if n.event_buf[i] == '\n' {
			if event_is_relevant(event_name(string(n.event_buf[start:i]))) {
				dirty = true
			}
			start = i + 1
		}
	}
	remove_range(&n.event_buf, 0, start)
	return dirty, true
}

focus_window :: proc(n: ^Niri, id: string) -> Maybe(protocol.Error) {
	return action(n, "FocusWindow", `"id":`, id)
}

close_window :: proc(n: ^Niri, id: string) -> Maybe(protocol.Error) {
	return action(n, "CloseWindow", `"id":`, id)
}

activate_workspace :: proc(n: ^Niri, id: string) -> Maybe(protocol.Error) {
	return action(n, "FocusWorkspace", `"reference":{"Id":`, id, "}")
}

// action sends {"Action":{"<name>":{<prefix><numeric id><suffix>}}}.
@(private)
action :: proc(n: ^Niri, name, prefix, id: string, suffix := "") -> Maybe(protocol.Error) {
	if _, ok := strconv.parse_u64(id); !ok {
		return protocol.make_error(.Invalid_Params, "niri ids are numbers")
	}
	body := strings.concatenate({`{"Action":{"`, name, `":{`, prefix, id, suffix, `}}}`}, context.temp_allocator)
	_, err := request(n, body, context.temp_allocator)
	return err
}

// event_name returns the variant name of an event line such as
// {"WindowClosed":{"id":4}}.
event_name :: proc(line: string) -> string {
	if !strings.has_prefix(line, `{"`) {
		return ""
	}
	rest := line[2:]
	end := strings.index_byte(rest, '"')
	if end < 0 {
		return ""
	}
	return rest[:end]
}

// event_is_relevant reports whether an event can change the Compositor
// Model. Focus timestamps, which change often and cannot, are ignored so they
// do not trigger refreshes. Layout changes can (a Window's column and row);
// the many that only change sizes leave the Model as it was, and the Daemon
// only tells Subscribers about lists that changed.
event_is_relevant :: proc(name: string) -> bool {
	switch name {
	case "WindowFocusTimestampChanged":
		return false
	}
	return strings.has_prefix(name, "Workspace") || strings.has_prefix(name, "Window")
}

// parse_outputs translates niri's Outputs map. Disabled outputs (no logical
// geometry) are left out. The result is sorted by position.
parse_outputs :: proc(v: json.Value, focused_name: string, allocator := context.allocator) -> []model.Output {
	obj, _ := v.(json.Object)
	outputs := make([dynamic]model.Output, 0, len(obj), allocator)
	for name, o in obj {
		logical, has_logical := jsonx.get_object(o, "logical")
		if !has_logical {
			continue
		}
		out := model.Output{
			name       = strings.clone(name, allocator),
			x          = jsonx.get_int(logical, "x"),
			y          = jsonx.get_int(logical, "y"),
			width      = jsonx.get_int(logical, "width"),
			height     = jsonx.get_int(logical, "height"),
			scale      = jsonx.get_f64(logical, "scale", 1),
			is_focused = name == focused_name,
		}
		make_name := jsonx.get_string(o, "make")
		model_name := jsonx.get_string(o, "model")
		out.description = strings.trim_space(strings.concatenate({make_name, " ", model_name}, allocator))
		if modes, has_modes := jsonx.get_array(o, "modes"); has_modes {
			current := jsonx.get_int(o, "current_mode", -1)
			if current >= 0 && int(current) < len(modes) {
				// niri reports refresh rates in millihertz.
				out.refresh_rate = f64(jsonx.get_int(modes[current], "refresh_rate")) / 1000
			}
		}
		append(&outputs, out)
	}
	slice.sort_by(outputs[:], proc(a, b: model.Output) -> bool {
		if a.x != b.x { return a.x < b.x }
		if a.y != b.y { return a.y < b.y }
		return a.name < b.name
	})
	return outputs[:]
}

// parse_workspaces translates niri's Workspaces array, sorted by Output and
// then by position on it.
parse_workspaces :: proc(v: json.Value, allocator := context.allocator) -> []model.Workspace {
	arr, _ := v.(json.Array)
	workspaces := make([dynamic]model.Workspace, 0, len(arr), allocator)
	for w in arr {
		id, ok := jsonx.get_id(w, "id", allocator)
		if !ok {
			continue
		}
		append(&workspaces, model.Workspace{
			id         = id,
			index      = jsonx.get_int(w, "idx"),
			name       = strings.clone(jsonx.get_string(w, "name"), allocator),
			output     = strings.clone(jsonx.get_string(w, "output"), allocator),
			is_active  = jsonx.get_bool(w, "is_active"),
			is_focused = jsonx.get_bool(w, "is_focused"),
			is_urgent  = jsonx.get_bool(w, "is_urgent"),
		})
	}
	slice.sort_by(workspaces[:], proc(a, b: model.Workspace) -> bool {
		if a.output != b.output { return a.output < b.output }
		return a.index < b.index
	})
	return workspaces[:]
}

// parse_windows translates niri's Windows array and returns the id of the
// focused Window ("" if none).
parse_windows :: proc(v: json.Value, allocator := context.allocator) -> (windows: []model.Window, focused_id: string) {
	arr, _ := v.(json.Array)
	list := make([dynamic]model.Window, 0, len(arr), allocator)
	for w in arr {
		id, ok := jsonx.get_id(w, "id", allocator)
		if !ok {
			continue
		}
		workspace_id, _ := jsonx.get_id(w, "workspace_id", allocator)
		win := model.Window{
			id            = id,
			title         = strings.clone(jsonx.get_string(w, "title"), allocator),
			app_id        = strings.clone(jsonx.get_string(w, "app_id"), allocator),
			workspace_id  = workspace_id,
			pid           = jsonx.get_int(w, "pid"),
			is_focused    = jsonx.get_bool(w, "is_focused"),
			is_floating   = jsonx.get_bool(w, "is_floating"),
			is_fullscreen = jsonx.get_bool(w, "is_fullscreen"),
			is_urgent     = jsonx.get_bool(w, "is_urgent"),
		}
		if layout, has_layout := jsonx.get_object(w, "layout"); has_layout {
			if pos, has_pos := jsonx.get_array(layout, "pos_in_scrolling_layout"); has_pos && len(pos) == 2 {
				win.column, _ = jsonx.as_int(pos[0])
				win.row, _ = jsonx.as_int(pos[1])
			}
		}
		if win.is_focused {
			focused_id = win.id
		}
		append(&list, win)
	}
	return list[:], focused_id
}
