package niri

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../../model"
import "../../protocol"

BINDS_FILE         :: "saturn-keybindings.kdl"
BINDS_INCLUDE_LINE :: `include "saturn-keybindings.kdl"`
MAX_INCLUDE_DEPTH  :: 8

// list_binds reads the bindings niri loads, from config.kdl and the files it
// includes, and those of Saturn's file.
list_binds :: proc(n: ^Niri, allocator := context.allocator) -> (model.Binds_List, Maybe(protocol.Error)) {
	_ = n
	main_path, saturn_path := config_paths(context.temp_allocator)
	if main_path == "" {
		return {}, protocol.make_error(.Internal_Error, "cannot locate the niri config")
	}
	return read_binds(main_path, saturn_path, nil, allocator), nil
}

// set_binds replaces Saturn's file with these bindings; niri reloads it by
// itself. The result is the new list.
set_binds :: proc(n: ^Niri, specs: []model.Bind_Spec, allocator := context.allocator) -> (list: model.Binds_List, err: Maybe(protocol.Error)) {
	body := format_binds_kdl(specs, context.temp_allocator) or_return
	main_path, saturn_path := config_paths(context.temp_allocator)
	if main_path == "" {
		return {}, protocol.make_error(.Internal_Error, "cannot locate the niri config")
	}
	dir := path_dir(saturn_path)
	if !os.is_dir(dir) {
		if err := os.make_directory_all(dir); err != nil {
			return {}, protocol.make_error(.Internal_Error, "cannot create the niri config directory")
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
	return list_binds(n, allocator)
}

// config_paths gives niri's main config ($NIRI_CONFIG, else config.kdl in
// the config directory) and Saturn's file beside it.
@(private)
config_paths :: proc(allocator := context.allocator) -> (main_path, saturn_path: string) {
	main_path = os.get_env("NIRI_CONFIG", allocator)
	if main_path == "" {
		dir := config_dir(context.temp_allocator)
		if dir == "" {
			return "", ""
		}
		main_path = strings.concatenate({dir, "/config.kdl"}, allocator)
	}
	saturn_path = path_join(path_dir(main_path), BINDS_FILE, allocator)
	return
}

@(private = "file")
Read_Bind :: struct {
	bind:     model.Bind,
	raw_keys: string,
	seq:      int,
	loaded:   bool,
}

@(private = "file")
Walk :: struct {
	saturn_path: string,
	files:       map[string]string, // for tests: the files by path; nil reads the disk
	binds:       [dynamic]Read_Bind,
	mod_key:     string,
	seq:         int,
	saturn_seq:  int, // -1 until Saturn's file is included
	visited:     map[string]bool,
	allocator:   runtime.Allocator,
}

// read_binds walks main_path and its includes in niri's order: a later
// binding of the same keys wins. With files, they are read from it instead
// of the disk.
read_binds :: proc(main_path, saturn_path: string, files: map[string]string, allocator := context.allocator) -> model.Binds_List {
	w := Walk{
		saturn_path = path_clean(saturn_path),
		files       = files,
		binds       = make([dynamic]Read_Bind, 0, 64, context.temp_allocator),
		mod_key     = "Super",
		saturn_seq  = -1,
		visited     = make(map[string]bool, 8, context.temp_allocator),
		allocator   = allocator,
	}
	walk_file(&w, path_clean(main_path), 0, false)

	include := "missing"
	if w.saturn_seq >= 0 {
		include = "last"
		for rb in w.binds {
			if rb.bind.source == "user" && rb.seq > w.saturn_seq {
				include = "early"
				break
			}
		}
	} else {
		// Not loaded by niri: read on its own, to be shown all the same.
		walk_file(&w, w.saturn_path, 0, true, loaded = false)
	}

	mod := keys_modifier(w.mod_key)
	for &rb in w.binds {
		rb.bind.keys = niri_keys(rb.raw_keys, mod, allocator)
	}
	// The last loaded binding of each keys is the one niri uses.
	for &rb, i in w.binds {
		rb.bind.active = rb.loaded
		if !rb.loaded {
			continue
		}
		for other in w.binds[i + 1:] {
			if other.loaded && strings.equal_fold(other.bind.keys, rb.bind.keys) {
				rb.bind.active = false
				break
			}
		}
	}

	out := make([]model.Bind, len(w.binds), allocator)
	for rb, i in w.binds {
		out[i] = rb.bind
	}
	return model.Binds_List{
		config_file  = strings.clone(saturn_path, allocator),
		main_config  = strings.clone(main_path, allocator),
		include      = include,
		include_line = BINDS_INCLUDE_LINE,
		mod_key      = strings.clone(model.MODIFIER_NAMES[mod], allocator),
		binds        = out,
	}
}

@(private = "file")
walk_file :: proc(w: ^Walk, path: string, depth: int, from_saturn: bool, loaded := true) {
	if depth > MAX_INCLUDE_DEPTH || path in w.visited {
		return
	}
	w.visited[path] = true
	text: string
	if w.files != nil {
		found: bool
		text, found = w.files[path]
		if !found {
			return
		}
	} else {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			return
		}
		text = string(data)
	}
	nodes, _ := kdl_parse(text, context.temp_allocator)
	dir := path_dir(path)
	for node in nodes {
		switch node.name {
		case "include":
			if len(node.args) == 0 {
				continue
			}
			target := resolve_path(dir, node.args[0].text)
			is_saturn := target == w.saturn_path
			if is_saturn {
				w.saturn_seq = w.seq
				w.seq += 1
			}
			walk_file(w, target, depth + 1, from_saturn || is_saturn, loaded)
		case "input":
			for c in node.children {
				if c.name == "mod-key" && len(c.args) > 0 {
					w.mod_key = c.args[0].text
				}
			}
		case "binds":
			for c in node.children {
				b, ok := bind_from_node(c, path, from_saturn, w.allocator)
				if !ok {
					continue
				}
				append(&w.binds, Read_Bind{bind = b, raw_keys = c.name, seq = w.seq, loaded = loaded})
				w.seq += 1
			}
		}
	}
}

@(private = "file")
resolve_path :: proc(dir, p: string) -> string {
	if strings.has_prefix(p, "~/") {
		home := os.get_env("HOME", context.temp_allocator)
		return path_join(home, p[2:])
	}
	if strings.has_prefix(p, "/") {
		return path_clean(p)
	}
	return path_join(dir, p)
}

@(private = "file")
path_dir :: proc(p: string) -> string {
	i := strings.last_index_byte(p, '/')
	return p[:i] if i > 0 else ("/" if i == 0 else ".")
}

@(private = "file")
path_clean :: proc(p: string, allocator := context.temp_allocator) -> string {
	s, _ := filepath.clean(p, allocator)
	return s
}

@(private = "file")
path_join :: proc(a, b: string, allocator := context.temp_allocator) -> string {
	return path_clean(strings.concatenate({a, "/", b}, context.temp_allocator), allocator)
}

// bind_from_node reads one node of a `binds` block: `Mod+T repeat=false
// hotkey-overlay-title="…" { action; }`.
@(private = "file")
bind_from_node :: proc(node: Kdl_Node, path: string, from_saturn: bool, allocator := context.allocator) -> (model.Bind, bool) {
	if len(node.children) == 0 {
		return {}, false
	}
	act := node.children[0]
	b := model.Bind{
		source = "saturn" if from_saturn else "user",
		file   = strings.clone(path, allocator),
	}
	opts := strings.builder_make(allocator)
	for p in node.props {
		if p.key == "hotkey-overlay-title" {
			// `null` hides it from the hotkey overlay: no title.
			if p.value.quoted {
				b.title = strings.clone(p.value.text, allocator)
			}
			continue
		}
		if strings.builder_len(opts) > 0 {
			strings.write_byte(&opts, ' ')
		}
		kdl_write_value(&opts, Kdl_Value{p.key, false})
		strings.write_byte(&opts, '=')
		kdl_write_value(&opts, p.value)
	}
	b.options = strings.to_string(opts)
	ab := strings.builder_make(allocator)
	kdl_write_node(&ab, act)
	b.action = strings.to_string(ab)

	switch act.name {
	case "spawn":
		cmd := make([]string, len(act.args), allocator)
		for a, i in act.args {
			cmd[i] = strings.clone(a.text, allocator)
		}
		b.command = cmd
	case "spawn-sh":
		if len(act.args) > 0 {
			b.command = slice.clone([]string{"sh", "-c", strings.clone(act.args[0].text, allocator)}, allocator)
		}
	}
	b.name = b.title if b.title != "" else action_name(act, allocator)
	b.category = action_category(act.name, node.name)
	return b, true
}

// action_name makes a readable name of an action: `focus-workspace 3` is
// "Focus Workspace 3", `spawn "kitty"` is "Run kitty".
action_name :: proc(act: Kdl_Node, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if act.name == "spawn" || act.name == "spawn-sh" {
		strings.write_string(&b, "Run")
		for a, i in act.args {
			strings.write_byte(&b, ' ')
			strings.write_string(&b, filepath.base(a.text) if i == 0 && act.name == "spawn" else a.text)
		}
		s := strings.to_string(b)
		if len(s) > 60 {
			return strings.concatenate({s[:57], "…"}, allocator)
		}
		return s
	}
	words := strings.split(act.name, "-", context.temp_allocator)
	for word, i in words {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		switch word {
		case "to", "or", "and", "on", "in", "of", "by":
			if i > 0 {
				strings.write_string(&b, word)
				continue
			}
		}
		if len(word) > 0 && word[0] >= 'a' && word[0] <= 'z' {
			strings.write_byte(&b, word[0] - 'a' + 'A')
			strings.write_string(&b, word[1:])
		} else {
			strings.write_string(&b, word)
		}
	}
	for a in act.args {
		strings.write_byte(&b, ' ')
		strings.write_string(&b, a.text)
	}
	return strings.to_string(b)
}

// action_category sorts an action into one of Bind's categories.
action_category :: proc(name, keys: string) -> string {
	if name == "spawn" || name == "spawn-sh" {
		return "media" if strings.contains(keys, "XF86") else "apps"
	}
	switch {
	case strings.contains(name, "screenshot"):
		return "screenshots"
	case strings.contains(name, "workspace"):
		return "workspaces"
	case strings.contains(name, "monitor"):
		return "monitors"
	case strings.contains(name, "window"), strings.contains(name, "column"),
	     strings.contains(name, "fullscreen"), strings.contains(name, "maximize"),
	     strings.contains(name, "consume"), strings.contains(name, "expel"),
	     strings.contains(name, "floating"), strings.contains(name, "tabbed"),
	     strings.contains(name, "width"), strings.contains(name, "height"),
	     strings.contains(name, "preset"):
		return "windows"
	}
	return "system"
}

// niri_modifier reads one of niri's modifier names; ok is false for a key.
@(private = "file")
niri_modifier :: proc(word: string) -> (model.Modifier, bool) {
	switch strings.to_lower(word, context.temp_allocator) {
	case "super", "win":                return .Super, true
	case "ctrl", "control":             return .Ctrl, true
	case "alt":                         return .Alt, true
	case "shift":                       return .Shift, true
	case "iso_level3_shift", "mod5":    return .ISO_Level3_Shift, true
	case "iso_level5_shift", "mod3":    return .ISO_Level5_Shift, true
	}
	return .Super, false
}

// keys_modifier is the modifier `mod-key` names; Super when it names none.
@(private = "file")
keys_modifier :: proc(name: string) -> model.Modifier {
	m, _ := niri_modifier(name)
	return m
}

// niri_keys turns niri's `Mod+Shift+t` into Bind's form, with `Mod` as mod.
niri_keys :: proc(raw: string, mod: model.Modifier, allocator := context.allocator) -> string {
	parts := strings.split(raw, "+", context.temp_allocator)
	mods: model.Modifiers
	for p, i in parts {
		if i == len(parts) - 1 {
			break
		}
		if strings.equal_fold(p, "mod") {
			mods += {mod}
		} else if m, ok := niri_modifier(p); ok {
			mods += {m}
		}
	}
	return model.keys_string(mods, parts[len(parts) - 1], allocator)
}

// format_binds_kdl writes Saturn's file. A spec's action and options, handed
// back from `binds.list`, are read and written again, so nothing but one
// action and its properties reaches the file.
format_binds_kdl :: proc(specs: []model.Bind_Spec, allocator := context.allocator) -> (string, Maybe(protocol.Error)) {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "// Saturn's key bindings. Saturn Settings writes this file as a whole:\n")
	strings.write_string(&b, "// keep your own bindings in config.kdl, which loads this one, last, with\n")
	strings.write_string(&b, "// " + BINDS_INCLUDE_LINE + "\n\nbinds {\n")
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

		act: Kdl_Node
		if len(spec.command) > 0 {
			args := make([]Kdl_Value, len(spec.command), context.temp_allocator)
			for c, i in spec.command {
				args[i] = Kdl_Value{c, true}
			}
			act = Kdl_Node{name = "spawn", args = args}
		} else {
			nodes, parsed := kdl_parse(spec.action, context.temp_allocator)
			if !parsed || len(nodes) != 1 {
				return "", protocol.make_error(.Invalid_Params, "a binding's action is not one niri action")
			}
			act = nodes[0]
		}
		opts: []Kdl_Prop
		if spec.options != "" {
			nodes, parsed := kdl_parse(strings.concatenate({"x ", spec.options}, context.temp_allocator), context.temp_allocator)
			if !parsed || len(nodes) != 1 || len(nodes[0].args) > 0 || len(nodes[0].children) > 0 {
				return "", protocol.make_error(.Invalid_Params, "a binding's options are not niri properties")
			}
			opts = nodes[0].props
		}
		props := make([dynamic]Kdl_Prop, 0, len(opts) + 1, context.temp_allocator)
		for p in opts {
			if p.key != "hotkey-overlay-title" {
				append(&props, p)
			}
		}
		if spec.title != "" {
			append(&props, Kdl_Prop{"hotkey-overlay-title", Kdl_Value{spec.title, true}})
		}
		strings.write_string(&b, "    ")
		kdl_write_node(&b, Kdl_Node{name = keys, props = props[:], children = []Kdl_Node{act}})
		strings.write_byte(&b, '\n')
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b), nil
}
