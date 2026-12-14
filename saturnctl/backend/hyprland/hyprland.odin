// Package hyprland is the Compositor Backend for Hyprland. Requests go to
// <instance>/.socket.sock, one command per connection, with the reply read
// until EOF. Events arrive on <instance>/.socket2.sock as "name>>data" lines.
package hyprland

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

// MAX_EVENT_LINE caps one line of the event socket, and so the event buffer,
// which holds at most one unterminated line. Hyprland's events are one
// "name>>data" line with a few fields and at most a Window title, so 1 MiB is
// far more than any real one. Still, a title can be longer (an XWayland
// Window's is an X11 property of any size), and any program in the Session
// can send a `custom>>` event of any size, so a longer line is dropped (see
// on_readable), not taken as a broken stream.
MAX_EVENT_LINE :: 1 << 20

Hyprland :: struct {
	dir:       string, // instance directory: $XDG_RUNTIME_DIR/hypr/<signature>
	event_fd:  linux.Fd,
	events:    eventlines.Lines,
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
	eventlines.destroy(&h.events)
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
	state.windows = parse_clients(clients, state.focused_window_id, state.outputs, state.workspaces, allocator)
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
	// on_readable drains until EAGAIN, so a blocking event socket would stall
	// the Daemon's loop: fail instead of keeping it.
	if nerr := unixsock.set_nonblocking(fd); nerr != .NONE {
		linux.close(fd)
		return protocol.make_error(.Compositor_Error, fmt.tprintf("cannot make the Hyprland event socket non-blocking: %v", nerr))
	}
	h.event_fd = fd
	return nil
}

event_fd :: proc(h: ^Hyprland) -> linux.Fd {
	return h.event_fd
}

// on_readable drains the event socket. dirty means the Compositor Model may
// have changed; alive is false once Hyprland closed the connection. An event line
// longer than MAX_EVENT_LINE is dropped, with a warning, and the stream goes
// on: dirty is then true, so the Daemon reloads the whole Compositor Model and
// misses nothing the event said.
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
		changed, dropped := eventlines.feed(&h.events, chunk[:r], MAX_EVENT_LINE, line_is_relevant)
		dirty ||= changed
		if dropped {
			log.warnf("Hyprland sent an event line longer than %d bytes; dropped it and reloading the Compositor Model", MAX_EVENT_LINE)
		}
	}
	return dirty, true
}

// line_is_relevant says whether an event line may change the Compositor Model.
line_is_relevant :: proc(line: string) -> bool {
	return event_is_relevant(event_name(line))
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

// set_appearance applies overrides live via Hyprland's keyword IPC and persists
// them to $XDG_CONFIG_HOME/hypr/saturn-appearance.conf.
set_appearance :: proc(h: ^Hyprland, app: model.Compositor_Appearance, allocator := context.allocator) -> (model.Compositor_Appearance_Result, Maybe(protocol.Error)) {
	if app.gaps >= 0 {
		_ = send_keyword(h, "general:gaps_out", fmt.tprintf("%d", app.gaps))
		_ = send_keyword(h, "general:gaps_in", fmt.tprintf("%d", app.gaps / 2))
	}
	if app.corner_radius >= 0 {
		_ = send_keyword(h, "decoration:rounding", fmt.tprintf("%d", app.corner_radius))
	}
	if app.border_size >= 0 {
		_ = send_keyword(h, "general:border_size", fmt.tprintf("%d", app.border_size))
	}
	if is_hex_color(app.border_color) {
		_ = send_keyword(h, "general:col.active_border", fmt.tprintf("rgb(%s)", app.border_color[1:]))
	}
	if is_safe_ident(app.cursor_theme) {
		size := app.cursor_size if app.cursor_size > 0 else 24
		cmd := fmt.tprintf("setcursor %s %d", app.cursor_theme, size)
		_, _ = request(h, cmd, context.temp_allocator)
	}
	if app.blur_enabled >= 0 {
		_ = send_keyword(h, "decoration:blur:enabled", "true" if app.blur_enabled == 1 else "false")
	}
	if app.blur_passes > 0 {
		_ = send_keyword(h, "decoration:blur:passes", fmt.tprintf("%d", app.blur_passes))
	}
	if app.blur_offset >= 0 {
		sz := max(i64(1), i64(app.blur_offset * 2.0 + 0.5))
		_ = send_keyword(h, "decoration:blur:size", fmt.tprintf("%d", sz))
	}
	if app.blur_noise >= 0 {
		_ = send_keyword(h, "decoration:blur:noise", fmt.tprintf("%.4f", app.blur_noise))
	}
	if app.blur_saturation >= 0 {
		vib := clamp((app.blur_saturation - 1.0) * 0.5, 0.0, 1.0)
		_ = send_keyword(h, "decoration:blur:vibrancy", fmt.tprintf("%.3f", vib))
	}

	dir := config_dir(context.temp_allocator)
	if dir == "" {
		return model.Compositor_Appearance_Result{}, nil
	}
	if !os.is_dir(dir) {
		if err := os.make_directory_all(dir); err != nil {
			return model.Compositor_Appearance_Result{}, nil
		}
	}
	target := strings.concatenate({dir, "/saturn-appearance.conf"}, allocator)
	tmp := strings.concatenate({dir, "/.saturn-appearance.conf.tmp"}, context.temp_allocator)
	body := format_appearance_conf(app, context.temp_allocator)
	if err := os.write_entire_file(tmp, transmute([]u8)body); err == nil {
		if rerr := os.rename(tmp, target); rerr != nil {
			os.remove(tmp)
		}
	}

	included := false
	main_cfg := strings.concatenate({dir, "/hyprland.conf"}, context.temp_allocator)
	if data, err := os.read_entire_file(main_cfg, context.temp_allocator); err == nil {
		included = strings.contains(string(data), "saturn-appearance.conf")
	}
	return model.Compositor_Appearance_Result{config_file = target, included = included}, nil
}

// configure_outputs applies live monitor changes via `keyword monitor` and
// persists them to $XDG_CONFIG_HOME/hypr/saturn-outputs.conf.
configure_outputs :: proc(h: ^Hyprland, configs: []model.Output_Config, allocator := context.allocator) -> (model.Outputs_Configure_Result, Maybe(protocol.Error)) {
	for cfg in configs {
		if !is_safe_ident(cfg.name) {
			return {}, protocol.make_error(.Invalid_Params, "invalid output name")
		}
		spec := format_monitor_rule(cfg, context.temp_allocator)
		_ = send_keyword(h, "monitor", spec)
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
	target := strings.concatenate({dir, "/saturn-outputs.conf"}, allocator)
	tmp := strings.concatenate({dir, "/.saturn-outputs.conf.tmp"}, context.temp_allocator)
	body := format_outputs_conf(configs, context.temp_allocator)
	if err := os.write_entire_file(tmp, transmute([]u8)body); err == nil {
		if rerr := os.rename(tmp, target); rerr != nil {
			os.remove(tmp)
		}
	}

	included := false
	main_cfg := strings.concatenate({dir, "/hyprland.conf"}, context.temp_allocator)
	if data, err := os.read_entire_file(main_cfg, context.temp_allocator); err == nil {
		included = strings.contains(string(data), "saturn-outputs.conf")
	}
	return model.Outputs_Configure_Result{config_file = target, included = included}, nil
}

format_outputs_conf :: proc(configs: []model.Output_Config, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "# Managed by saturnctl (Saturn Settings).\n")
	strings.write_string(&b, "# Add `source = ~/.config/hypr/saturn-outputs.conf` to hyprland.conf.\n\n")
	for cfg in configs {
		if !is_safe_ident(cfg.name) {
			continue
		}
		fmt.sbprintf(&b, "monitor = %s\n", format_monitor_rule(cfg, context.temp_allocator))
	}
	return strings.to_string(b)
}

@(private)
format_monitor_rule :: proc(cfg: model.Output_Config, allocator := context.allocator) -> string {
	mode := "preferred"
	if cfg.has_mode && cfg.width > 0 && cfg.height > 0 {
		if cfg.refresh_rate > 0 {
			mode = fmt.tprintf("%dx%d@%.2f", cfg.width, cfg.height, cfg.refresh_rate)
		} else {
			mode = fmt.tprintf("%dx%d", cfg.width, cfg.height)
		}
	}
	pos := "auto"
	if cfg.has_pos {
		pos = fmt.tprintf("%dx%d", cfg.x, cfg.y)
	}
	scale_str := "auto"
	if cfg.scale > 0 {
		scale_str = fmt.tprintf("%g", cfg.scale)
	}
	if t_num, ok := hypr_transform_num(cfg.transform); ok {
		return fmt.aprintf("%s,%s,%s,%s,transform,%d", cfg.name, mode, pos, scale_str, t_num, allocator = allocator)
	}
	return fmt.aprintf("%s,%s,%s,%s", cfg.name, mode, pos, scale_str, allocator = allocator)
}

@(private)
hypr_transform_name :: proc(n: i64) -> string {
	switch n {
	case 0: return "normal"
	case 1: return "90"
	case 2: return "180"
	case 3: return "270"
	case 4: return "flipped"
	case 5: return "flipped-90"
	case 6: return "flipped-180"
	case 7: return "flipped-270"
	}
	return "normal"
}

@(private)
hypr_transform_num :: proc(name: string) -> (i64, bool) {
	switch name {
	case "normal":      return 0, true
	case "90":          return 1, true
	case "180":         return 2, true
	case "270":         return 3, true
	case "flipped":     return 4, true
	case "flipped-90":  return 5, true
	case "flipped-180": return 6, true
	case "flipped-270": return 7, true
	}
	return 0, false
}

@(private)
parse_hypr_modes :: proc(m: json.Value, cur_w, cur_h: i64, cur_hz: f64, allocator := context.allocator) -> []model.Output_Mode {
	modes := make([dynamic]model.Output_Mode, 0, 8, allocator)
	if arr, has_arr := jsonx.get_array(m, "availableModes"); has_arr {
		for item in arr {
			s, is_s := item.(json.String)
			if !is_s {
				continue
			}
			// Format: "2560x1440@144.00Hz"
			x_idx := strings.index_byte(s, 'x')
			at_idx := strings.index_byte(s, '@')
			if x_idx <= 0 || at_idx <= x_idx + 1 {
				continue
			}
			w, w_ok := strconv.parse_i64(s[:x_idx])
			h, h_ok := strconv.parse_i64(s[x_idx + 1:at_idx])
			hz_str := strings.trim_suffix(s[at_idx + 1:], "Hz")
			hz, hz_ok := strconv.parse_f64(hz_str)
			if !w_ok || !h_ok || !hz_ok {
				continue
			}
			is_cur := (w == cur_w && h == cur_h && math.abs(hz - cur_hz) < 0.6)
			append(&modes, model.Output_Mode{
				width        = w,
				height       = h,
				refresh_rate = hz,
				is_current   = is_cur,
			})
		}
	}
	if len(modes) == 0 && cur_w > 0 && cur_h > 0 {
		append(&modes, model.Output_Mode{
			width        = cur_w,
			height       = cur_h,
			refresh_rate = cur_hz,
			is_preferred = true,
			is_current   = true,
		})
	}
	return modes[:]
}

format_appearance_conf :: proc(app: model.Compositor_Appearance, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "# Managed by saturnctl (Saturn Settings).\n")
	strings.write_string(&b, "# Add `source = ~/.config/hypr/saturn-appearance.conf` to hyprland.conf.\n\n")

	if app.gaps >= 0 || app.border_size >= 0 || is_hex_color(app.border_color) {
		strings.write_string(&b, "general {\n")
		if app.gaps >= 0 {
			fmt.sbprintf(&b, "    gaps_out = %d\n", app.gaps)
			fmt.sbprintf(&b, "    gaps_in = %d\n", app.gaps / 2)
		}
		if app.border_size >= 0 {
			fmt.sbprintf(&b, "    border_size = %d\n", app.border_size)
		}
		if is_hex_color(app.border_color) {
			fmt.sbprintf(&b, "    col.active_border = rgb(%s)\n", app.border_color[1:])
		}
		strings.write_string(&b, "}\n\n")
	}

	has_blur := app.blur_enabled >= 0 || app.blur_passes > 0 || app.blur_offset >= 0 || app.blur_noise >= 0 || app.blur_saturation >= 0
	if app.corner_radius >= 0 || has_blur {
		strings.write_string(&b, "decoration {\n")
		if app.corner_radius >= 0 {
			fmt.sbprintf(&b, "    rounding = %d\n", app.corner_radius)
		}
		if has_blur {
			strings.write_string(&b, "    blur {\n")
			if app.blur_enabled >= 0 {
				fmt.sbprintf(&b, "        enabled = %s\n", "true" if app.blur_enabled == 1 else "false")
			}
			if app.blur_passes > 0 {
				fmt.sbprintf(&b, "        passes = %d\n", app.blur_passes)
			}
			if app.blur_offset >= 0 {
				sz := max(i64(1), i64(app.blur_offset * 2.0 + 0.5))
				fmt.sbprintf(&b, "        size = %d\n", sz)
			}
			if app.blur_noise >= 0 {
				fmt.sbprintf(&b, "        noise = %.4f\n", app.blur_noise)
			}
			if app.blur_saturation >= 0 {
				vib := clamp((app.blur_saturation - 1.0) * 0.5, 0.0, 1.0)
				fmt.sbprintf(&b, "        vibrancy = %.3f\n", vib)
			}
			strings.write_string(&b, "    }\n")
		}
		strings.write_string(&b, "}\n\n")
	}

	if is_safe_ident(app.cursor_theme) {
		fmt.sbprintf(&b, "env = XCURSOR_THEME,%s\n", app.cursor_theme)
	}
	if app.cursor_size > 0 {
		fmt.sbprintf(&b, "env = XCURSOR_SIZE,%d\n", app.cursor_size)
	} else if is_safe_ident(app.cursor_theme) {
		strings.write_string(&b, "env = XCURSOR_SIZE,24\n")
	}
	return strings.to_string(b)
}

@(private)
send_keyword :: proc(h: ^Hyprland, key, val: string) -> Maybe(protocol.Error) {
	cmd := strings.concatenate({"keyword ", key, " ", val}, context.temp_allocator)
	_, err := request(h, cmd, context.temp_allocator)
	return err
}

@(private)
config_dir :: proc(allocator := context.allocator) -> string {
	xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	if xdg != "" {
		return strings.concatenate({xdg, "/hypr"}, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if home == "" {
		return ""
	}
	return strings.concatenate({home, "/.config/hypr"}, allocator)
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
		if c < 0x20 || c == ' ' || c == ';' || c == '"' || c == '\\' || c == '\n' || c == '\r' {
			return false
		}
	}
	return true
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
	     "changefloatingmode", "fullscreen", "pin",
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
		phys_w := jsonx.get_int(m, "width")
		phys_h := jsonx.get_int(m, "height")
		width := i64(math.round(f64(phys_w) / scale))
		height := i64(math.round(f64(phys_h) / scale))
		t_num := jsonx.get_int(m, "transform")
		if t_num % 2 == 1 {
			width, height = height, width
		}
		hz := jsonx.get_f64(m, "refreshRate")
		append(&outputs, model.Output{
			name         = strings.clone(jsonx.get_string(m, "name"), allocator),
			description  = strings.clone(jsonx.get_string(m, "description"), allocator),
			x            = jsonx.get_int(m, "x"),
			y            = jsonx.get_int(m, "y"),
			width        = width,
			height       = height,
			scale        = scale,
			refresh_rate = hz,
			transform    = hypr_transform_name(t_num),
			is_focused   = jsonx.get_bool(m, "focused"),
			modes        = parse_hypr_modes(m, phys_w, phys_h, hz, allocator),
		})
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

// parse_clients translates j/clients, leaving out unmapped clients. When
// outputs and workspaces are provided, each Window's global `at` position is
// translated into Output-local coordinates.
parse_clients :: proc(
	v: json.Value,
	focused_address: string,
	outputs: []model.Output = nil,
	workspaces: []model.Workspace = nil,
	allocator := context.allocator,
) -> []model.Window {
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
		win := model.Window{
			id            = strings.clone(address, allocator),
			title         = strings.clone(jsonx.get_string(c, "title"), allocator),
			app_id        = strings.clone(jsonx.get_string(c, "class"), allocator),
			workspace_id  = workspace_id,
			pid           = max(jsonx.get_int(c, "pid"), 0),
			is_focused    = address == focused_address,
			is_floating   = jsonx.get_bool(c, "floating"),
			is_fullscreen = jsonx.get_bool(c, "fullscreen"),
		}
		if at, has_at := jsonx.get_array(c, "at"); has_at && len(at) == 2 {
			if sz, has_sz := jsonx.get_array(c, "size"); has_sz && len(sz) == 2 {
				gx, ok_x := jsonx.as_int(at[0])
				gy, ok_y := jsonx.as_int(at[1])
				w, ok_w := jsonx.as_int(sz[0])
				h, ok_h := jsonx.as_int(sz[1])
				if ok_x && ok_y && ok_w && ok_h && w > 0 && h > 0 {
					ox, oy := output_origin_for_workspace(workspace_id, outputs, workspaces)
					win.x = gx - ox
					win.y = gy - oy
					win.width = w
					win.height = h
					win.has_geometry = true
				}
			}
		}
		append(&windows, win)
	}
	return windows[:]
}

@(private)
output_origin_for_workspace :: proc(
	workspace_id: string,
	outputs: []model.Output,
	workspaces: []model.Workspace,
) -> (x, y: i64) {
	if workspace_id == "" || len(outputs) == 0 || len(workspaces) == 0 {
		return 0, 0
	}
	out_name := ""
	for ws in workspaces {
		if ws.id == workspace_id {
			out_name = ws.output
			break
		}
	}
	if out_name == "" {
		return 0, 0
	}
	for o in outputs {
		if o.name == out_name {
			return o.x, o.y
		}
	}
	return 0, 0
}
