package daemon

import "core:encoding/json"
import "core:mem/virtual"
import "core:log"
import "core:strings"
import "core:sys/linux"

import "../backend"
import "../files"
import "../jsonx"
import "../model"
import "../protocol"
import "../session"
import "../system"

// Cache holds the latest Compositor Model and its JSON encodings, all
// allocated in one arena that is thrown away on the next refresh. Lists are
// served straight from the JSON, and comparing the JSON tells which lists
// changed.
Cache :: struct {
	arena:      virtual.Arena,
	state:      model.Compositor_State,
	outputs:    string,
	workspaces: string,
	windows:    string,
	focused:    string, // the Focused Window as JSON, or "null"
}

@(private)
handle_line :: proc(d: ^Daemon, c: ^Client, line: string) {
	b := strings.builder_make(context.temp_allocator)
	req, perr := protocol.parse_request(line, context.temp_allocator)
	if err, failed := perr.?; failed {
		protocol.write_error(&b, req.id, err)
		send(d, c, strings.to_string(b))
		return
	}

	result, herr := call(d, c, req)
	if err, failed := herr.?; failed {
		protocol.write_error(&b, req.id, err)
		send(d, c, strings.to_string(b))
		return
	}
	protocol.write_result(&b, req.id, result)
	send(d, c, strings.to_string(b))

	// A new subscriber gets the current state right after the reply.
	if req.method == "subscribe" {
		send_initial_events(d, c)
	}
}

// call runs one method and returns its result as JSON text.
@(private)
call :: proc(d: ^Daemon, c: ^Client, req: protocol.Request) -> (result: string, err: Maybe(protocol.Error)) {
	ta := context.temp_allocator
	switch req.method {
	case "daemon.info":
		Info :: struct {
			name:             string,
			version:          string,
			protocol_version: int,
			pid:              int,
		}
		return to_json(Info{protocol.NAME, protocol.VERSION, protocol.PROTOCOL_VERSION, int(linux.getpid())}, ta), nil

	case "session.info":
		return session_json(d, ta), nil

	case "outputs.list":
		cache := require_compositor(d) or_return
		return cache.outputs, nil
	case "workspaces.list":
		cache := require_compositor(d) or_return
		return cache.workspaces, nil
	case "windows.list":
		cache := require_compositor(d) or_return
		return cache.windows, nil
	case "windows.focused":
		cache := require_compositor(d) or_return
		return cache.focused, nil

	case "windows.focus":
		_ = require_compositor(d) or_return
		id := param_id(req.params) or_return
		backend.focus_window(d.backend, id) or_return
		return "null", nil
	case "windows.close":
		_ = require_compositor(d) or_return
		id := param_id(req.params) or_return
		backend.close_window(d.backend, id) or_return
		return "null", nil
	case "workspaces.activate":
		_ = require_compositor(d) or_return
		id := param_id(req.params) or_return
		backend.activate_workspace(d.backend, id) or_return
		return "null", nil
	case "compositor.set_appearance":
		_ = require_compositor(d) or_return
		app := param_appearance(req.params) or_return
		res := backend.set_appearance(d.backend, app, ta) or_return
		return to_json(res, ta), nil
	case "outputs.configure":
		_ = require_compositor(d) or_return
		cfgs := param_outputs_configure(req.params, ta) or_return
		res := backend.configure_outputs(d.backend, cfgs, ta) or_return
		refresh_cache(d, true)
		return to_json(res, ta), nil

	case "binds.list":
		_ = require_compositor(d) or_return
		res := backend.list_binds(d.backend, ta) or_return
		return to_json(res, ta), nil
	case "binds.set":
		_ = require_compositor(d) or_return
		specs := param_binds(req.params, ta) or_return
		res := backend.set_binds(d.backend, specs, ta) or_return
		return to_json(res, ta), nil

	case "system.host":
		return d.host_json, nil
	case "system.stats":
		return to_json(system.read_stats(&d.sampler), ta), nil

	case "files.search":
		if d.files == nil {
			return "", protocol.make_error(.Not_Supported, "file indexer is disabled")
		}
		query, opts := param_files_search(req.params) or_return
		resp := files.search(d.files, query, opts, ta)
		return files_search_json(resp, ta), nil
	case "files.status":
		return to_json(files.status(d.files), ta), nil
	case "files.reindex":
		if d.files == nil {
			return "", protocol.make_error(.Not_Supported, "file indexer is disabled")
		}
		Started :: struct {
			started: bool,
		}
		return to_json(Started{files.request_reindex(d.files)}, ta), nil

	case "subscribe":
		topics := param_topics(req.params) or_return
		c.topics = topics
		return topics_json(topics, ta), nil
	case "unsubscribe":
		c.topics = {}
		return "null", nil
	}
	return "", protocol.make_error(.Unknown_Method, strings.concatenate({"unknown method: ", req.method}, ta))
}

@(private)
require_compositor :: proc(d: ^Daemon) -> (^Cache, Maybe(protocol.Error)) {
	if d.backend == nil {
		return nil, protocol.make_error(.No_Compositor, "no compositor detected")
	}
	if d.cache == nil {
		return nil, protocol.make_error(.Compositor_Error, "compositor state is not available yet")
	}
	return d.cache, nil
}

// param_id reads params.id, given as a string or a number.
@(private)
param_id :: proc(params: json.Object) -> (string, Maybe(protocol.Error)) {
	if v, found := params["id"]; found {
		if id, ok := jsonx.id_string(v, context.temp_allocator); ok && id != "" {
			return id, nil
		}
	}
	return "", protocol.make_error(.Invalid_Params, "params.id (string or number) is required")
}

@(private)
param_appearance :: proc(params: json.Object) -> (model.Compositor_Appearance, Maybe(protocol.Error)) {
	app := model.Compositor_Appearance{
		gaps            = -1,
		corner_radius   = -1,
		border_size     = -1,
		cursor_size     = -1,
		blur_enabled    = -1,
		blur_passes     = -1,
		blur_offset     = -1,
		blur_noise      = -1,
		blur_saturation = -1,
	}
	if v, ok := params["gaps"]; ok {
		if n, valid := json_nonneg_int(v, 0, 128); valid {
			app.gaps = n
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.gaps must be an integer between 0 and 128")
		}
	}
	if v, ok := params["corner_radius"]; ok {
		if n, valid := json_nonneg_int(v, 0, 64); valid {
			app.corner_radius = n
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.corner_radius must be an integer between 0 and 64")
		}
	}
	if v, ok := params["border_size"]; ok {
		if n, valid := json_nonneg_int(v, 0, 32); valid {
			app.border_size = n
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.border_size must be an integer between 0 and 32")
		}
	}
	if v, ok := params["border_color"]; ok {
		if s, is_str := v.(json.String); is_str {
			app.border_color = s
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.border_color must be a string")
		}
	}
	if v, ok := params["cursor_theme"]; ok {
		if s, is_str := v.(json.String); is_str {
			app.cursor_theme = s
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.cursor_theme must be a string")
		}
	}
	if v, ok := params["cursor_size"]; ok {
		if n, valid := json_nonneg_int(v, 8, 128); valid {
			app.cursor_size = n
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.cursor_size must be an integer between 8 and 128")
		}
	}
	if v, ok := params["blur_enabled"]; ok {
		if b, is_bool := v.(json.Boolean); is_bool {
			app.blur_enabled = 1 if b else 0
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.blur_enabled must be a boolean")
		}
	}
	if v, ok := params["blur_passes"]; ok {
		if n, valid := json_nonneg_int(v, 1, 8); valid {
			app.blur_passes = n
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.blur_passes must be an integer between 1 and 8")
		}
	}
	if v, ok := params["blur_offset"]; ok {
		if f, valid := json_float_range(v, 0.0, 20.0); valid {
			app.blur_offset = f
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.blur_offset must be a number between 0 and 20")
		}
	}
	if v, ok := params["blur_noise"]; ok {
		if f, valid := json_float_range(v, 0.0, 1.0); valid {
			app.blur_noise = f
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.blur_noise must be a number between 0 and 1")
		}
	}
	if v, ok := params["blur_saturation"]; ok {
		if f, valid := json_float_range(v, 0.0, 2.0); valid {
			app.blur_saturation = f
		} else {
			return {}, protocol.make_error(.Invalid_Params, "params.blur_saturation must be a number between 0 and 2")
		}
	}
	return app, nil
}

@(private)
param_outputs_configure :: proc(params: json.Object, allocator := context.allocator) -> ([]model.Output_Config, Maybe(protocol.Error)) {
	v, found := params["outputs"]
	if !found {
		return nil, protocol.make_error(.Invalid_Params, "params.outputs array is required")
	}
	arr, is_arr := v.(json.Array)
	if !is_arr || len(arr) == 0 {
		return nil, protocol.make_error(.Invalid_Params, "params.outputs must be a non-empty array")
	}
	cfgs := make([dynamic]model.Output_Config, 0, len(arr), allocator)
	for item in arr {
		obj, is_obj := item.(json.Object)
		if !is_obj {
			return nil, protocol.make_error(.Invalid_Params, "each output entry must be an object")
		}
		name := jsonx.get_string(item, "name")
		if name == "" {
			return nil, protocol.make_error(.Invalid_Params, "each output entry requires a name")
		}
		cfg := model.Output_Config{
			name       = strings.clone(name, allocator),
			transform  = strings.clone(jsonx.get_string(item, "transform"), allocator),
			scale      = jsonx.get_f64(item, "scale", 0),
			is_primary = jsonx.get_bool(item, "is_primary"),
		}
		_, has_x := obj["x"]
		_, has_y := obj["y"]
		if has_x && has_y {
			cfg.has_pos = true
			cfg.x = jsonx.get_int(item, "x")
			cfg.y = jsonx.get_int(item, "y")
		}
		_, has_w := obj["width"]
		_, has_h := obj["height"]
		if has_w && has_h {
			cfg.has_mode = true
			cfg.width = jsonx.get_int(item, "width")
			cfg.height = jsonx.get_int(item, "height")
			cfg.refresh_rate = jsonx.get_f64(item, "refresh_rate", 0)
		}
		append(&cfgs, cfg)
	}
	return cfgs[:], nil
}

// param_binds reads params.binds: [{"keys", "title"?, "command"? | "action",
// "options"?}].
@(private)
param_binds :: proc(params: json.Object, allocator := context.allocator) -> ([]model.Bind_Spec, Maybe(protocol.Error)) {
	v, found := params["binds"]
	arr, is_arr := v.(json.Array)
	if !found || !is_arr {
		return nil, protocol.make_error(.Invalid_Params, "params.binds array is required")
	}
	specs := make([]model.Bind_Spec, len(arr), allocator)
	for item, i in arr {
		if _, is_obj := item.(json.Object); !is_obj {
			return nil, protocol.make_error(.Invalid_Params, "each binding must be an object")
		}
		spec := model.Bind_Spec{
			keys    = strings.clone(jsonx.get_string(item, "keys"), allocator),
			title   = strings.clone(jsonx.get_string(item, "title"), allocator),
			action  = strings.clone(jsonx.get_string(item, "action"), allocator),
			options = strings.clone(jsonx.get_string(item, "options"), allocator),
		}
		if cmd, has_cmd := item.(json.Object)["command"]; has_cmd {
			words, is_words := cmd.(json.Array)
			if !is_words {
				return nil, protocol.make_error(.Invalid_Params, "a binding's command must be an array of strings")
			}
			out := make([]string, len(words), allocator)
			for w, j in words {
				s, is_str := w.(json.String)
				if !is_str {
					return nil, protocol.make_error(.Invalid_Params, "a binding's command must be an array of strings")
				}
				out[j] = strings.clone(s, allocator)
			}
			spec.command = out
		}
		if len(spec.command) == 0 && spec.action == "" {
			return nil, protocol.make_error(.Invalid_Params, "a binding needs a command or an action")
		}
		specs[i] = spec
	}
	return specs, nil
}

@(private)
param_files_search :: proc(params: json.Object) -> (query: string, opts: files.Search_Options, err: Maybe(protocol.Error)) {
	opts.limit = files.DEFAULT_SEARCH_LIMIT
	if params == nil {
		return "", opts, nil
	}
	if v, ok := params["query"]; ok {
		s, is_str := v.(json.String)
		if !is_str {
			return "", opts, protocol.make_error(.Invalid_Params, "params.query must be a string")
		}
		query = s
	}
	if v, ok := params["limit"]; ok {
		n, valid := json_nonneg_int(v, 1, files.MAX_SEARCH_LIMIT)
		if !valid {
			return "", opts, protocol.make_error(.Invalid_Params, "params.limit must be an integer between 1 and 100")
		}
		opts.limit = int(n)
	}
	if v, ok := params["dirs_only"]; ok {
		b, is_bool := v.(json.Boolean)
		if !is_bool {
			return "", opts, protocol.make_error(.Invalid_Params, "params.dirs_only must be a boolean")
		}
		opts.dirs_only = b
	}
	return query, opts, nil
}

// files_search_json always serializes results as a JSON array ("[]", never
// "null") so clients can iterate without nil checks.
@(private)
files_search_json :: proc(resp: files.Search_Response, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"ready":`)
	strings.write_string(&b, "true" if resp.ready else "false")
	strings.write_string(&b, `,"indexing":`)
	strings.write_string(&b, "true" if resp.indexing else "false")
	strings.write_string(&b, `,"total":`)
	jsonx.write_value(&b, resp.total)
	strings.write_string(&b, `,"results":`)
	if len(resp.results) == 0 {
		strings.write_string(&b, "[]")
	} else {
		strings.write_string(&b, to_json(resp.results, context.temp_allocator))
	}
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private)
json_nonneg_int :: proc(v: json.Value, lo, hi: i64) -> (i64, bool) {
	#partial switch n in v {
	case json.Integer:
		if n < lo || n > hi {
			return 0, false
		}
		return n, true
	case json.Float:
		iv := i64(n)
		if f64(iv) != n || iv < lo || iv > hi {
			return 0, false
		}
		return iv, true
	}
	return 0, false
}

@(private)
json_float_range :: proc(v: json.Value, lo, hi: f64) -> (f64, bool) {
	#partial switch n in v {
	case json.Float:
		if n < lo || n > hi {
			return 0, false
		}
		return n, true
	case json.Integer:
		fv := f64(n)
		if fv < lo || fv > hi {
			return 0, false
		}
		return fv, true
	}
	return 0, false
}

// param_topics reads params.topics; without it, every topic is subscribed.
@(private)
param_topics :: proc(params: json.Object) -> (Topics, Maybe(protocol.Error)) {
	v, found := params["topics"]
	if !found {
		return ~Topics{}, nil
	}
	arr, is_arr := v.(json.Array)
	if !is_arr {
		return {}, protocol.make_error(.Invalid_Params, "params.topics must be an array of strings")
	}
	topics: Topics
	for t in arr {
		name, _ := t.(json.String)
		switch name {
		case "compositor": topics += {.Compositor}
		case "system":     topics += {.System}
		case:
			return {}, protocol.make_error(.Invalid_Params, "unknown topic; use \"compositor\" or \"system\"")
		}
	}
	return topics, nil
}

@(private)
topics_json :: proc(topics: Topics, allocator := context.allocator) -> string {
	names := make([dynamic]string, 0, 2, context.temp_allocator)
	if .Compositor in topics {
		append(&names, "compositor")
	}
	if .System in topics {
		append(&names, "system")
	}
	Result :: struct {
		topics: []string,
	}
	return to_json(Result{names[:]}, allocator)
}

@(private)
session_json :: proc(d: ^Daemon, allocator := context.allocator) -> string {
	Info :: struct {
		compositor:         string,
		connected:          bool,
		compositor_version: string,
		source:             string,
		endpoint:           string,
		instance:           string,
		desktop:            string,
		session_type:       string,
		wayland_display:    string,
		socket:             string,
	}
	return to_json(Info{
		compositor         = model.kind_name(d.session.compositor),
		connected          = d.backend != nil,
		compositor_version = d.compositor_version,
		source             = session.source_name(d.session.source),
		endpoint           = d.session.endpoint,
		instance           = d.session.instance,
		desktop            = d.session.desktop,
		session_type       = d.session.session_type,
		wayland_display    = d.session.wayland_display,
		socket             = d.socket_path,
	}, allocator)
}

@(private)
state_json :: proc(d: ^Daemon, cache: ^Cache, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"compositor":`)
	jsonx.write_string_literal(&b, model.kind_name(backend.kind(d.backend)))
	strings.write_string(&b, `,"outputs":`)
	strings.write_string(&b, cache.outputs)
	strings.write_string(&b, `,"workspaces":`)
	strings.write_string(&b, cache.workspaces)
	strings.write_string(&b, `,"windows":`)
	strings.write_string(&b, cache.windows)
	strings.write_string(&b, `,"focused_window":`)
	strings.write_string(&b, cache.focused)
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private)
send_initial_events :: proc(d: ^Daemon, c: ^Client) {
	b := strings.builder_make(context.temp_allocator)
	if .Compositor in c.topics && d.backend != nil && d.cache != nil {
		protocol.write_event(&b, "state", state_json(d, d.cache, context.temp_allocator))
	}
	if .System in c.topics {
		protocol.write_event(&b, "system.stats", to_json(system.read_stats(&d.sampler), context.temp_allocator))
	}
	if strings.builder_len(b) > 0 {
		send(d, c, strings.to_string(b))
	}
}

// refresh_cache re-reads the Compositor Model. With broadcast, subscribers
// get one event per list whose JSON changed.
@(private)
refresh_cache :: proc(d: ^Daemon, broadcast_changes: bool) {
	next := new(Cache)
	if err := virtual.arena_init_growing(&next.arena); err != nil {
		log.errorf("cannot allocate the state cache: %v", err)
		free(next)
		return
	}
	a := virtual.arena_allocator(&next.arena)
	state, rerr := backend.refresh(d.backend, a)
	if err, failed := rerr.?; failed {
		log.warnf("cannot read compositor state: %s", err.message)
		destroy_cache(next)
		return
	}
	next.state = state
	next.outputs = to_json(state.outputs, a)
	next.workspaces = to_json(state.workspaces, a)
	next.windows = to_json(state.windows, a)
	next.focused = "null"
	if w, ok := model.focused_window(state); ok {
		next.focused = to_json(w, a)
	}

	prev := d.cache
	d.cache = next
	if prev == nil {
		return
	}
	if broadcast_changes {
		if next.outputs != prev.outputs {
			broadcast(d, .Compositor, "outputs.changed", next.outputs)
		}
		if next.workspaces != prev.workspaces {
			broadcast(d, .Compositor, "workspaces.changed", next.workspaces)
		}
		if next.windows != prev.windows {
			broadcast(d, .Compositor, "windows.changed", next.windows)
		}
		if next.focused != prev.focused {
			broadcast(d, .Compositor, "focus.changed", next.focused)
		}
	}
	destroy_cache(prev)
}

@(private)
destroy_cache :: proc(c: ^Cache) {
	virtual.arena_destroy(&c.arena)
	free(c)
}

@(private)
to_json :: proc(v: any, allocator := context.allocator) -> string {
	return jsonx.to_json(v, allocator)
}

@(private)
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}
