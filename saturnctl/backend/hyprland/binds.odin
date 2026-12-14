package hyprland

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "../../jsonx"
import "../../model"
import "../../protocol"

BINDS_FILE :: "saturn-keybindings.conf"

// list_binds reads Hyprland's live bindings (`binds`) and Saturn's file,
// which tells Saturn's from the user's.
list_binds :: proc(h: ^Hyprland, allocator := context.allocator) -> (list: model.Binds_List, err: Maybe(protocol.Error)) {
	live := request_json(h, "j/binds", context.temp_allocator) or_return
	main_path, saturn_path := binds_paths(context.temp_allocator)
	if main_path == "" {
		return {}, protocol.make_error(.Internal_Error, "cannot locate the Hyprland config")
	}
	saturn_text, main_text: string
	if data, err := os.read_entire_file(saturn_path, context.temp_allocator); err == nil {
		saturn_text = string(data)
	}
	if data, err := os.read_entire_file(main_path, context.temp_allocator); err == nil {
		main_text = string(data)
	}
	return parse_binds(live, saturn_text, main_text, main_path, saturn_path, allocator), nil
}

// set_binds replaces Saturn's file with these bindings and has Hyprland read
// its config again. The result is the new list.
set_binds :: proc(h: ^Hyprland, specs: []model.Bind_Spec, allocator := context.allocator) -> (list: model.Binds_List, err: Maybe(protocol.Error)) {
	body := format_binds_conf(specs, context.temp_allocator) or_return
	main_path, saturn_path := binds_paths(context.temp_allocator)
	if main_path == "" {
		return {}, protocol.make_error(.Internal_Error, "cannot locate the Hyprland config")
	}
	dir := config_dir(context.temp_allocator)
	if !os.is_dir(dir) {
		if err := os.make_directory_all(dir); err != nil {
			return {}, protocol.make_error(.Internal_Error, "cannot create the Hyprland config directory")
		}
	}
	tmp := strings.concatenate({dir, "/.", BINDS_FILE, ".tmp"}, context.temp_allocator)
	if err := os.write_entire_file(tmp, transmute([]u8)body); err != nil {
		return {}, protocol.make_error(.Internal_Error, "cannot write " + BINDS_FILE)
	}
	if err := os.rename(tmp, saturn_path); err != nil {
		os.remove(tmp)
		return {}, protocol.make_error(.Internal_Error, "cannot replace " + BINDS_FILE)
	}
	_, _ = request(h, "reload", context.temp_allocator)
	return list_binds(h, allocator)
}

@(private)
binds_paths :: proc(allocator := context.allocator) -> (main_path, saturn_path: string) {
	dir := config_dir(context.temp_allocator)
	if dir == "" {
		return "", ""
	}
	return strings.concatenate({dir, "/hyprland.conf"}, allocator), strings.concatenate({dir, "/", BINDS_FILE}, allocator)
}

@(private = "file")
Saturn_Line :: struct {
	keys:       string,
	dispatcher: string,
	arg:        string,
	flags:      string,
	title:      string,
	found:      bool,
}

// parse_binds puts together `binds` (live), Saturn's file and the main
// config, which says whether Saturn's file is sourced.
parse_binds :: proc(live: json.Value, saturn_text, main_text, main_path, saturn_path: string, allocator := context.allocator) -> model.Binds_List {
	saturn := parse_saturn_conf(saturn_text)
	include := source_state(main_text)

	out := make([dynamic]model.Bind, 0, 64, allocator)
	arr, _ := live.(json.Array)
	for v in arr {
		if jsonx.get_string(v, "submap") != "" {
			continue
		}
		key := hypr_key_name(jsonx.get_string(v, "key"))
		if key == "" {
			continue
		}
		keys := model.keys_string(mask_modifiers(jsonx.get_int(v, "modmask")), key, allocator)
		dispatcher := jsonx.get_string(v, "dispatcher")
		arg := jsonx.get_string(v, "arg")
		b := model.Bind{
			keys    = keys,
			action  = strings.concatenate({dispatcher, ", ", arg}, allocator),
			options = live_flags(v, allocator),
			source  = "user",
			active  = true,
		}
		if jsonx.get_bool(v, "has_description") {
			b.title = strings.clone(jsonx.get_string(v, "description"), allocator)
		}
		for &s in saturn {
			if !s.found && strings.equal_fold(s.keys, keys) && s.dispatcher == dispatcher && s.arg == arg {
				s.found = true
				b.source = "saturn"
				b.file = strings.clone(saturn_path, allocator)
				break
			}
		}
		fill_bind(&b, dispatcher, arg, allocator)
		append(&out, b)
	}
	// Bindings of Saturn's file that Hyprland hasn't loaded.
	for s in saturn {
		if s.found {
			continue
		}
		b := model.Bind{
			keys    = strings.clone(s.keys, allocator),
			action  = strings.concatenate({s.dispatcher, ", ", s.arg}, allocator),
			options = strings.clone(s.flags, allocator),
			title   = strings.clone(s.title, allocator),
			source  = "saturn",
			file    = strings.clone(saturn_path, allocator),
		}
		fill_bind(&b, s.dispatcher, s.arg, allocator)
		append(&out, b)
	}
	return model.Binds_List{
		config_file  = strings.clone(saturn_path, allocator),
		main_config  = strings.clone(main_path, allocator),
		include      = include,
		include_line = "source = " + BINDS_FILE,
		mod_key      = "Super",
		binds        = out[:],
	}
}

@(private = "file")
fill_bind :: proc(b: ^model.Bind, dispatcher, arg: string, allocator := context.allocator) {
	if dispatcher == "exec" {
		b.command = slice.clone([]string{"sh", "-c", strings.clone(arg, allocator)}, allocator)
	}
	b.name = b.title if b.title != "" else dispatcher_name(dispatcher, arg, allocator)
	b.category = dispatcher_category(dispatcher, b.keys)
}

// source_state says where the main config sources Saturn's file: "last",
// "early" (bindings come after it) or "missing".
@(private = "file")
source_state :: proc(main_text: string) -> string {
	state := "missing"
	text := main_text
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "#") {
			continue
		}
		if strings.has_prefix(l, "source") && strings.contains(l, BINDS_FILE) {
			state = "last"
		} else if state == "last" && strings.has_prefix(l, "bind") {
			state = "early"
		}
	}
	return state
}

// parse_saturn_conf reads the `bind…` lines of Saturn's file.
@(private = "file")
parse_saturn_conf :: proc(text: string) -> []Saturn_Line {
	out := make([dynamic]Saturn_Line, 0, 16, context.temp_allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		eq := strings.index_byte(l, '=')
		if !strings.has_prefix(l, "bind") || eq < 0 {
			continue
		}
		kind := strings.trim_space(l[4:eq])
		described := strings.has_suffix(kind, "d")
		flags := kind[:len(kind) - 1] if described else kind
		fields := strings.split(l[eq + 1:], ",", context.temp_allocator)
		need := 4 if described else 3
		if len(fields) < need {
			continue
		}
		mods := strings.trim_space(fields[0])
		key := hypr_key_name(strings.trim_space(fields[1]))
		s := Saturn_Line{flags = flags}
		next := 2
		if described {
			s.title = strings.trim_space(fields[2])
			next = 3
		}
		s.dispatcher = strings.trim_space(fields[next])
		if next + 1 < len(fields) {
			s.arg = strings.trim_space(strings.join(fields[next + 1:], ",", context.temp_allocator))
		}
		s.keys = model.keys_string(word_modifiers(mods), key, context.temp_allocator)
		append(&out, s)
	}
	return out[:]
}

@(private = "file")
MASKS := [model.Modifier]i64{
	.Super            = 64,
	.Ctrl             = 4,
	.Alt              = 8,
	.Shift            = 1,
	.ISO_Level3_Shift = 128, // MOD5
	.ISO_Level5_Shift = 32,  // MOD3
}

@(private = "file")
HYPR_MOD_WORDS := [model.Modifier]string{
	.Super            = "SUPER",
	.Ctrl             = "CTRL",
	.Alt              = "ALT",
	.Shift            = "SHIFT",
	.ISO_Level3_Shift = "MOD5",
	.ISO_Level5_Shift = "MOD3",
}

@(private = "file")
mask_modifiers :: proc(mask: i64) -> model.Modifiers {
	mods: model.Modifiers
	for m in model.Modifier {
		if mask & MASKS[m] != 0 {
			mods += {m}
		}
	}
	return mods
}

@(private = "file")
word_modifiers :: proc(words: string) -> model.Modifiers {
	mods: model.Modifiers
	up := strings.to_upper(words, context.temp_allocator)
	for m in model.Modifier {
		if strings.contains(up, HYPR_MOD_WORDS[m]) {
			mods += {m}
		}
	}
	if strings.contains(up, "WIN") || strings.contains(up, "LOGO") || strings.contains(up, "MOD4") {
		mods += {.Super}
	}
	if strings.contains(up, "CONTROL") {
		mods += {.Ctrl}
	}
	return mods
}

@(private = "file")
MOUSE_KEYS := [?][2]string{
	{"mouse_up", "WheelScrollUp"},
	{"mouse_down", "WheelScrollDown"},
	{"mouse_left", "WheelScrollLeft"},
	{"mouse_right", "WheelScrollRight"},
	{"mouse:272", "MouseLeft"},
	{"mouse:273", "MouseRight"},
	{"mouse:274", "MouseMiddle"},
	{"mouse:275", "MouseBack"},
	{"mouse:276", "MouseForward"},
}

// hypr_key_name turns Hyprland's key into Bind's name; "" for one it can't
// name (key codes).
hypr_key_name :: proc(key: string) -> string {
	for m in MOUSE_KEYS {
		if key == m[0] {
			return m[1]
		}
	}
	if key == "" || strings.has_prefix(key, "code:") || strings.has_prefix(key, "mouse") {
		return ""
	}
	return key
}

@(private = "file")
hypr_key :: proc(name: string) -> string {
	for m in MOUSE_KEYS {
		if name == m[1] {
			return m[0]
		}
	}
	return name
}

@(private = "file")
live_flags :: proc(v: json.Value, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if jsonx.get_bool(v, "locked")        { strings.write_byte(&b, 'l') }
	if jsonx.get_bool(v, "release")       { strings.write_byte(&b, 'r') }
	if jsonx.get_bool(v, "longPress")     { strings.write_byte(&b, 'o') }
	if jsonx.get_bool(v, "repeat")        { strings.write_byte(&b, 'e') }
	if jsonx.get_bool(v, "non_consuming") { strings.write_byte(&b, 'n') }
	if jsonx.get_bool(v, "mouse")         { strings.write_byte(&b, 'm') }
	return strings.to_string(b)
}

// dispatcher_name makes a readable name: `exec kitty` is "Run kitty",
// `movetoworkspace 3` is "Move to Workspace 3".
dispatcher_name :: proc(dispatcher, arg: string, allocator := context.allocator) -> string {
	NAMES :: [?][2]string{
		{"exec", "Run"},
		{"killactive", "Close Window"},
		{"forcekillactive", "Kill Window"},
		{"workspace", "Focus Workspace"},
		{"movetoworkspace", "Move to Workspace"},
		{"movetoworkspacesilent", "Move to Workspace Silently"},
		{"togglefloating", "Toggle Floating"},
		{"fullscreen", "Fullscreen"},
		{"movefocus", "Move Focus"},
		{"movewindow", "Move Window"},
		{"swapwindow", "Swap Window"},
		{"resizeactive", "Resize Window"},
		{"togglesplit", "Toggle Split"},
		{"pseudo", "Pseudotile"},
		{"pin", "Pin Window"},
		{"centerwindow", "Center Window"},
		{"focusmonitor", "Focus Monitor"},
		{"movecurrentworkspacetomonitor", "Move Workspace to Monitor"},
		{"togglespecialworkspace", "Toggle Special Workspace"},
		{"exit", "Quit Hyprland"},
		{"dpms", "Monitors Power"},
	}
	label := dispatcher
	for n in NAMES {
		if n[0] == dispatcher {
			label = n[1]
		}
	}
	s := label if arg == "" else fmt.aprintf("%s %s", label, arg, allocator = context.temp_allocator)
	if len(s) > 60 {
		s = strings.concatenate({s[:57], "…"}, context.temp_allocator)
	}
	return strings.clone(s, allocator)
}

dispatcher_category :: proc(dispatcher, keys: string) -> string {
	switch {
	case dispatcher == "exec" || dispatcher == "execr":
		return "media" if strings.contains(keys, "XF86") else "apps"
	case strings.contains(dispatcher, "workspace"):
		return "workspaces"
	case strings.contains(dispatcher, "monitor"):
		return "monitors"
	case strings.contains(dispatcher, "window"), strings.contains(dispatcher, "active"),
	     strings.contains(dispatcher, "focus"), strings.contains(dispatcher, "float"),
	     strings.contains(dispatcher, "fullscreen"), strings.contains(dispatcher, "split"),
	     dispatcher == "pseudo", dispatcher == "pin":
		return "windows"
	}
	return "system"
}

// format_binds_conf writes Saturn's file. Each key is unbound first, so a
// binding of the user's for the same keys gives way to Saturn's, as later
// bindings do in niri; the user's file is never touched.
format_binds_conf :: proc(specs: []model.Bind_Spec, allocator := context.allocator) -> (string, Maybe(protocol.Error)) {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "# Saturn's key bindings. Saturn Settings writes this file as a whole: keep\n")
	strings.write_string(&b, "# your own bindings in hyprland.conf, which loads this one, last, with\n")
	strings.write_string(&b, "# source = " + BINDS_FILE + "\n\n")
	seen := make([dynamic]string, 0, len(specs), context.temp_allocator)
	for spec in specs {
		mods, key, ok := model.keys_parse(spec.keys)
		if !ok {
			return "", protocol.make_error(.Invalid_Params, "invalid keys in params.binds")
		}
		keys := model.keys_string(mods, key, context.temp_allocator)
		for k in seen {
			if strings.equal_fold(k, keys) {
				return "", protocol.make_error(.Invalid_Params, "the same keys appear twice in params.binds")
			}
		}
		append(&seen, keys)

		dispatcher, arg: string
		if len(spec.command) > 0 {
			dispatcher = "exec"
			arg = shell_join(spec.command, context.temp_allocator)
		} else {
			comma := strings.index(spec.action, ",")
			if comma < 0 {
				dispatcher = strings.trim_space(spec.action)
			} else {
				dispatcher = strings.trim_space(spec.action[:comma])
				arg = strings.trim_space(spec.action[comma + 1:])
			}
		}
		if !is_conf_text(dispatcher) || dispatcher == "" || !is_conf_text(arg) || !is_conf_text(spec.title) {
			return "", protocol.make_error(.Invalid_Params, "a binding's action is not one Hyprland dispatcher")
		}
		for c in spec.options {
			if !strings.contains_rune("lroenm", c) {
				return "", protocol.make_error(.Invalid_Params, "a binding's options are not Hyprland bind flags")
			}
		}
		words := strings.builder_make(context.temp_allocator)
		for m in model.Modifier {
			if m in mods {
				if strings.builder_len(words) > 0 {
					strings.write_byte(&words, ' ')
				}
				strings.write_string(&words, HYPR_MOD_WORDS[m])
			}
		}
		mod_text := strings.to_string(words)
		hkey := hypr_key(key)
		fmt.sbprintf(&b, "unbind = %s, %s\n", mod_text, hkey)
		title, _ := strings.replace_all(spec.title, ",", "", context.temp_allocator)
		if title != "" {
			fmt.sbprintf(&b, "bind%sd = %s, %s, %s, %s, %s\n", spec.options, mod_text, hkey, title, dispatcher, arg)
		} else {
			fmt.sbprintf(&b, "bind%s = %s, %s, %s, %s\n", spec.options, mod_text, hkey, dispatcher, arg)
		}
	}
	return strings.to_string(b), nil
}

// is_conf_text is false for text that could end a line of the config.
@(private = "file")
is_conf_text :: proc(s: string) -> bool {
	for c in s {
		if c == '\n' || c == '\r' || c == 0 {
			return false
		}
	}
	return true
}

// shell_join quotes a command's words for `exec`, which runs a shell.
@(private = "file")
shell_join :: proc(words: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for w, i in words {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		plain := len(w) > 0
		for c in w {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '/', '=', ':', '@', '+':
			case:
				plain = false
			}
		}
		if plain {
			strings.write_string(&b, w)
			continue
		}
		strings.write_byte(&b, '\'')
		escaped, _ := strings.replace_all(w, "'", `'\''`, context.temp_allocator)
		strings.write_string(&b, escaped)
		strings.write_byte(&b, '\'')
	}
	return strings.to_string(b)
}
