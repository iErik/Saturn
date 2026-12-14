// Package niri is the Compositor Backend for niri. It talks to niri's IPC
// socket ($NIRI_SOCKET): one JSON request per connection, and a separate
// long-lived connection for the event stream.
package niri

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

import "../../eventlines"
import "../../jsonx"
import "../../model"
import "../../protocol"
import "../../unixsock"

REQUEST_TIMEOUT_MS :: 2000
MAX_REPLY          :: 16 << 20

// MAX_EVENT_LINE caps one line of the event stream, and so the event buffer,
// which holds at most one unterminated line. niri's largest events are the
// full lists it sends when the stream starts and on bulk changes
// (WindowsChanged, WorkspacesChanged): the same data as a "Windows" reply, a
// few hundred bytes per Window, so tens of KiB in practice. The cap matches
// MAX_REPLY, which already bounds that reply. A longer line is dropped (see
// on_readable), not kept.
MAX_EVENT_LINE :: MAX_REPLY

Niri :: struct {
	socket_path: string,
	event_fd:    linux.Fd, // -1 until start_events succeeds
	events:      eventlines.Lines,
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
	eventlines.destroy(&n.events)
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
	// on_readable drains until EAGAIN, so a blocking event socket would stall
	// the Daemon's loop: fail instead of keeping it.
	if nerr := unixsock.set_nonblocking(fd); nerr != .NONE {
		linux.close(fd)
		return protocol.make_error(.Compositor_Error, fmt.tprintf("cannot make the niri event stream non-blocking: %v", nerr))
	}
	n.event_fd = fd
	return nil
}

event_fd :: proc(n: ^Niri) -> linux.Fd {
	return n.event_fd
}

// on_readable drains the event stream. dirty means the Compositor Model may
// have changed; alive is false once niri closed the connection. An event line
// longer than MAX_EVENT_LINE is dropped, with a warning, and the stream goes
// on: dirty is then true, so the Daemon reloads the whole Compositor Model and
// misses nothing the event said.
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
		changed, dropped := eventlines.feed(&n.events, chunk[:r], MAX_EVENT_LINE, line_is_relevant)
		dirty ||= changed
		if dropped {
			log.warnf("niri sent an event line longer than %d bytes; dropped it and reloading the Compositor Model", MAX_EVENT_LINE)
		}
	}
	return dirty, true
}

// line_is_relevant says whether an event line may change the Compositor Model.
line_is_relevant :: proc(line: string) -> bool {
	return event_is_relevant(event_name(line))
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

// set_appearance writes Saturn's compositor appearance overrides to
// $XDG_CONFIG_HOME/niri/saturn-appearance.kdl (or ~/.config/niri/...). Niri
// hot-reloads included files automatically once config.kdl includes it.
set_appearance :: proc(n: ^Niri, app: model.Compositor_Appearance, allocator := context.allocator) -> (model.Compositor_Appearance_Result, Maybe(protocol.Error)) {
	_ = n
	dir := config_dir(context.temp_allocator)
	if dir == "" {
		return {}, protocol.make_error(.Internal_Error, "cannot locate niri config directory")
	}
	if !os.is_dir(dir) {
		if err := os.make_directory_all(dir); err != nil {
			return {}, protocol.make_error(.Internal_Error, "cannot create niri config directory")
		}
	}

	target := strings.concatenate({dir, "/saturn-appearance.kdl"}, allocator)
	tmp := strings.concatenate({dir, "/.saturn-appearance.kdl.tmp"}, context.temp_allocator)
	body := format_appearance_kdl(app, context.temp_allocator)

	if err := os.write_entire_file(tmp, transmute([]u8)body); err != nil {
		return {}, protocol.make_error(.Internal_Error, "cannot write saturn-appearance.kdl")
	}
	if err := os.rename(tmp, target); err != nil {
		os.remove(tmp)
		return {}, protocol.make_error(.Internal_Error, "cannot replace saturn-appearance.kdl")
	}

	included := false
	main_cfg := strings.concatenate({dir, "/config.kdl"}, context.temp_allocator)
	if data, err := os.read_entire_file(main_cfg, context.temp_allocator); err == nil {
		included = strings.contains(string(data), "saturn-appearance.kdl")
	}
	return model.Compositor_Appearance_Result{config_file = target, included = included}, nil
}

// format_output_mode_ipc builds the exact niri Output Mode IPC JSON.
format_output_mode_ipc :: proc(name: string, width, height: i64, refresh_rate: f64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"Output":{"output":`)
	jsonx.write_string_literal(&b, name)
	if refresh_rate > 0 {
		fmt.sbprintf(&b, `,"action":{{"Mode":{{"mode":{{"Specific":{{"width":%d,"height":%d,"refresh":%.3f}}}}}}}}`, width, height, refresh_rate)
	} else {
		fmt.sbprintf(&b, `,"action":{{"Mode":{{"mode":{{"Specific":{{"width":%d,"height":%d,"refresh":null}}}}}}}}`, width, height)
	}
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

format_output_scale_ipc :: proc(name: string, scale: f64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"Output":{"output":`)
	jsonx.write_string_literal(&b, name)
	fmt.sbprintf(&b, `,"action":{{"Scale":{{"scale":{{"Specific":%.4f}}}}}}}}}}`, scale)
	return strings.to_string(b)
}

format_output_transform_ipc :: proc(name, niri_transform: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"Output":{"output":`)
	jsonx.write_string_literal(&b, name)
	strings.write_string(&b, `,"action":{"Transform":{"transform":"`)
	strings.write_string(&b, niri_transform)
	strings.write_string(&b, `"}}}}`)
	return strings.to_string(b)
}

format_output_position_ipc :: proc(name: string, x, y: i64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"Output":{"output":`)
	jsonx.write_string_literal(&b, name)
	fmt.sbprintf(&b, `,"action":{{"Position":{{"position":{{"Specific":{{"x":%d,"y":%d}}}}}}}}}}}}`, x, y)
	return strings.to_string(b)
}

// configure_outputs applies live Output changes via niri's Output IPC and
// persists them to $XDG_CONFIG_HOME/niri/saturn-outputs.kdl.
configure_outputs :: proc(n: ^Niri, configs: []model.Output_Config, allocator := context.allocator) -> (model.Outputs_Configure_Result, Maybe(protocol.Error)) {
	for cfg in configs {
		if !is_safe_ident(cfg.name) {
			return {}, protocol.make_error(.Invalid_Params, "invalid output name")
		}
		if cfg.has_mode && cfg.width > 0 && cfg.height > 0 {
			body := format_output_mode_ipc(cfg.name, cfg.width, cfg.height, cfg.refresh_rate, context.temp_allocator)
			_, err := request(n, body, context.temp_allocator)
			if err != nil {
				return {}, err
			}
		}
		if cfg.scale > 0 {
			body := format_output_scale_ipc(cfg.name, cfg.scale, context.temp_allocator)
			_, err := request(n, body, context.temp_allocator)
			if err != nil {
				return {}, err
			}
		}
		if cfg.transform != "" {
			nt, valid := niri_ipc_transform(cfg.transform)
			if !valid {
				return {}, protocol.make_error(.Invalid_Params, "unknown transform value")
			}
			body := format_output_transform_ipc(cfg.name, nt, context.temp_allocator)
			_, err := request(n, body, context.temp_allocator)
			if err != nil {
				return {}, err
			}
		}
		if cfg.has_pos {
			body := format_output_position_ipc(cfg.name, cfg.x, cfg.y, context.temp_allocator)
			_, err := request(n, body, context.temp_allocator)
			if err != nil {
				return {}, err
			}
		}
	}

	dir := config_dir(context.temp_allocator)
	if dir == "" {
		return model.Outputs_Configure_Result{}, nil
	}
	if !os.is_dir(dir) {
		if err := os.make_directory_all(dir); err != nil {
			return model.Outputs_Configure_Result{}, nil
		}
	}

	target := strings.concatenate({dir, "/saturn-outputs.kdl"}, allocator)
	tmp := strings.concatenate({dir, "/.saturn-outputs.kdl.tmp"}, context.temp_allocator)
	body := format_outputs_kdl(configs, context.temp_allocator)
	if err := os.write_entire_file(tmp, transmute([]u8)body); err == nil {
		if rerr := os.rename(tmp, target); rerr != nil {
			os.remove(tmp)
		}
	}

	included := false
	main_cfg := strings.concatenate({dir, "/config.kdl"}, context.temp_allocator)
	if data, err := os.read_entire_file(main_cfg, context.temp_allocator); err == nil {
		included = strings.contains(string(data), "saturn-outputs.kdl")
	}
	return model.Outputs_Configure_Result{config_file = target, included = included}, nil
}

format_outputs_kdl :: proc(configs: []model.Output_Config, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "// Managed by saturnctl (Saturn Settings).\n")
	strings.write_string(&b, "// Add `include \"saturn-outputs.kdl\"` to ~/.config/niri/config.kdl.\n\n")
	for cfg in configs {
		if !is_safe_ident(cfg.name) {
			continue
		}
		fmt.sbprintf(&b, "output \"%s\" {{\n", cfg.name)
		if cfg.has_mode && cfg.width > 0 && cfg.height > 0 {
			if cfg.refresh_rate > 0 {
				fmt.sbprintf(&b, "    mode \"%dx%d@%.3f\"\n", cfg.width, cfg.height, cfg.refresh_rate)
			} else {
				fmt.sbprintf(&b, "    mode \"%dx%d\"\n", cfg.width, cfg.height)
			}
		}
		if cfg.scale > 0 {
			fmt.sbprintf(&b, "    scale %g\n", cfg.scale)
		}
		if cfg.transform != "" {
			fmt.sbprintf(&b, "    transform \"%s\"\n", cfg.transform)
		}
		if cfg.has_pos {
			fmt.sbprintf(&b, "    position x=%d y=%d\n", cfg.x, cfg.y)
		}
		if cfg.is_primary {
			strings.write_string(&b, "    focus-at-startup\n")
		}
		strings.write_string(&b, "}\n\n")
	}
	return strings.to_string(b)
}

@(private)
normalize_transform :: proc(raw: string) -> string {
	switch raw {
	case "Normal", "normal":           return "normal"
	case "90", "_90":                  return "90"
	case "180", "_180":                return "180"
	case "270", "_270":                return "270"
	case "Flipped", "flipped":         return "flipped"
	case "Flipped90", "flipped-90":    return "flipped-90"
	case "Flipped180", "flipped-180":  return "flipped-180"
	case "Flipped270", "flipped-270":  return "flipped-270"
	}
	return "normal"
}

@(private)
niri_ipc_transform :: proc(norm: string) -> (string, bool) {
	switch norm {
	case "normal", "Normal":           return "Normal", true
	case "90", "_90":                  return "90", true
	case "180", "_180":                return "180", true
	case "270", "_270":                return "270", true
	case "flipped", "Flipped":         return "Flipped", true
	case "flipped-90", "Flipped90":    return "Flipped90", true
	case "flipped-180", "Flipped180":  return "Flipped180", true
	case "flipped-270", "Flipped270":  return "Flipped270", true
	}
	return "", false
}

// format_appearance_kdl renders a KDL include file for niri from the given
// Compositor_Appearance overrides.
format_appearance_kdl :: proc(app: model.Compositor_Appearance, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "// Managed by saturnctl (Saturn Settings).\n")
	strings.write_string(&b, "// Add `include \"saturn-appearance.kdl\"` to ~/.config/niri/config.kdl.\n\n")

	if app.gaps >= 0 || app.border_size >= 0 || is_hex_color(app.border_color) {
		strings.write_string(&b, "layout {\n")
		if app.gaps >= 0 {
			fmt.sbprintf(&b, "    gaps %d\n", app.gaps)
		}
		if app.border_size >= 0 || is_hex_color(app.border_color) {
			strings.write_string(&b, "    focus-ring {\n        off\n    }\n")
			strings.write_string(&b, "    border {\n")
			if app.border_size == 0 {
				strings.write_string(&b, "        off\n")
			} else {
				strings.write_string(&b, "        on\n")
				if app.border_size > 0 {
					fmt.sbprintf(&b, "        width %d\n", app.border_size)
				}
				if is_hex_color(app.border_color) {
					fmt.sbprintf(&b, "        active-color \"%s\"\n", app.border_color)
				}
			}
			strings.write_string(&b, "    }\n")
		}
		strings.write_string(&b, "}\n\n")
	}

	if app.corner_radius >= 0 {
		strings.write_string(&b, "window-rule {\n")
		fmt.sbprintf(&b, "    geometry-corner-radius %d\n", app.corner_radius)
		strings.write_string(&b, "    clip-to-geometry true\n")
		strings.write_string(&b, "}\n\n")
	}

	// Keep Saturn's translucent Liquid Glass windows floating without Niri's
	// opaque backing rectangle behind them.
	strings.write_string(&b, "window-rule {\n")
	strings.write_string(&b, "    match app-id=\"^saturn\\\\.settings$\"\n")
	strings.write_string(&b, "    open-floating true\n")
	strings.write_string(&b, "    draw-border-with-background false\n")
	strings.write_string(&b, "}\n\n")

	if is_safe_ident(app.cursor_theme) || app.cursor_size > 0 {
		strings.write_string(&b, "cursor {\n")
		if is_safe_ident(app.cursor_theme) {
			fmt.sbprintf(&b, "    xcursor-theme \"%s\"\n", app.cursor_theme)
		}
		if app.cursor_size > 0 {
			fmt.sbprintf(&b, "    xcursor-size %d\n", app.cursor_size)
		}
		strings.write_string(&b, "}\n\n")
	}

	has_blur := app.blur_enabled >= 0 || app.blur_passes > 0 || app.blur_offset >= 0 || app.blur_noise >= 0 || app.blur_saturation >= 0
	if has_blur {
		strings.write_string(&b, "blur {\n")
		if app.blur_enabled == 0 {
			strings.write_string(&b, "    off\n")
		} else {
			if app.blur_enabled == 1 {
				strings.write_string(&b, "    on\n")
			}
			if app.blur_passes > 0 {
				fmt.sbprintf(&b, "    passes %d\n", app.blur_passes)
			}
			if app.blur_offset >= 0 {
				fmt.sbprintf(&b, "    offset %.2f\n", app.blur_offset)
			}
			if app.blur_noise >= 0 {
				fmt.sbprintf(&b, "    noise %.4f\n", app.blur_noise)
			}
			if app.blur_saturation >= 0 {
				fmt.sbprintf(&b, "    saturation %.2f\n", app.blur_saturation)
			}
		}
		strings.write_string(&b, "}\n")
	}

	return strings.to_string(b)
}

@(private)
config_dir :: proc(allocator := context.allocator) -> string {
	xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	if xdg != "" {
		return strings.concatenate({xdg, "/niri"}, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if home == "" {
		return ""
	}
	return strings.concatenate({home, "/.config/niri"}, allocator)
}

@(private)
is_hex_color :: proc(s: string) -> bool {
	if len(s) != 7 || s[0] != '#' {
		return false
	}
	for c in s[1:] {
		switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

@(private)
is_safe_ident :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for c in s {
		if c < 0x20 || c == '"' || c == '\\' || c == '\n' || c == '\r' {
			return false
		}
	}
	return true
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
			transform  = normalize_transform(jsonx.get_string(logical, "transform", "Normal")),
			is_focused = name == focused_name,
		}
		make_name := jsonx.get_string(o, "make")
		model_name := jsonx.get_string(o, "model")
		out.description = strings.trim_space(strings.concatenate({make_name, " ", model_name}, allocator))
		if modes, has_modes := jsonx.get_array(o, "modes"); has_modes {
			current := jsonx.get_int(o, "current_mode", -1)
			parsed_modes := make([dynamic]model.Output_Mode, 0, len(modes), allocator)
			for m, idx in modes {
				mw := jsonx.get_int(m, "width")
				mh := jsonx.get_int(m, "height")
				// niri reports refresh rates in millihertz.
				mr := f64(jsonx.get_int(m, "refresh_rate")) / 1000
				is_cur := current >= 0 && idx == int(current)
				if is_cur {
					out.refresh_rate = mr
				}
				append(&parsed_modes, model.Output_Mode{
					width        = mw,
					height       = mh,
					refresh_rate = mr,
					is_preferred = jsonx.get_bool(m, "is_preferred"),
					is_current   = is_cur,
				})
			}
			out.modes = parsed_modes[:]
		}
		append(&outputs, out)
	}
	slice.sort_by(outputs[:], proc(a, b: model.Output) -> bool {
		if a.x != b.x { return a.x < b.x }
		if a.y != b.y { return a.y < b.y }
		return a.name < b.name
	})
	has_origin := false
	for &o in outputs {
		if o.x == 0 && o.y == 0 {
			o.is_primary = true
			has_origin = true
			break
		}
	}
	if !has_origin && len(outputs) > 0 {
		outputs[0].is_primary = true
	}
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
			if sz, has_sz := jsonx.get_array(layout, "tile_size"); has_sz && len(sz) == 2 {
				if fw, ok_w := json_f64(sz[0]); ok_w {
					win.width = i64(math.round(fw))
				}
				if fh, ok_h := json_f64(sz[1]); ok_h {
					win.height = i64(math.round(fh))
				}
			}
			if wp, has_wp := jsonx.get_array(layout, "tile_pos_in_workspace_view"); has_wp && len(wp) == 2 {
				fx, ok_x := json_f64(wp[0])
				fy, ok_y := json_f64(wp[1])
				if ok_x && ok_y && win.width > 0 && win.height > 0 {
					win.x = i64(math.round(fx))
					win.y = i64(math.round(fy))
					win.has_geometry = true
				}
			}
		}
		if win.is_focused {
			focused_id = win.id
		}
		append(&list, win)
	}
	return list[:], focused_id
}

@(private)
json_f64 :: proc(v: json.Value) -> (f64, bool) {
	#partial switch x in v {
	case json.Float:
		return x, true
	case json.Integer:
		return f64(x), true
	}
	return 0, false
}
