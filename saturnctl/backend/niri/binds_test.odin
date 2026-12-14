package niri

import "core:strings"
import "core:testing"

import "../../model"

@(private = "file")
fixture_files :: proc(saturn: string, include_saturn := true) -> map[string]string {
	files := make(map[string]string, 4, context.temp_allocator)
	main := #load("testdata/binds/config.kdl", string)
	if !include_saturn {
		main, _ = strings.replace_all(main, `include "saturn-keybindings.kdl"`, "", context.temp_allocator)
	}
	files["/cfg/niri/config.kdl"] = main
	files["/cfg/niri/more.kdl"] = #load("testdata/binds/more.kdl", string)
	files["/cfg/niri/saturn-keybindings.kdl"] = saturn
	return files
}

@(private = "file")
find_bind :: proc(list: model.Binds_List, keys: string, source := "") -> (model.Bind, bool) {
	for b in list.binds {
		if b.keys == keys && (source == "" || b.source == source) {
			return b, true
		}
	}
	return {}, false
}

@(test)
test_read_binds :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	files := fixture_files(#load("testdata/binds/saturn-keybindings.kdl", string))
	list := read_binds("/cfg/niri/config.kdl", "/cfg/niri/saturn-keybindings.kdl", files)

	testing.expect_value(t, list.include, "last")
	testing.expect_value(t, list.mod_key, "Alt")
	testing.expect_value(t, list.include_line, `include "saturn-keybindings.kdl"`)
	// 9 in config.kdl (the commented-out block left out), 1 in more.kdl, 2 in
	// Saturn's file.
	testing.expect_value(t, len(list.binds), 12)

	b, ok := find_bind(list, "Alt+Return")
	testing.expect(t, ok)
	testing.expect_value(t, b.title, "Open a Terminal")
	testing.expect_value(t, b.name, "Open a Terminal")
	testing.expect_value(t, b.action, `spawn "kitty"`)
	testing.expect_value(t, b.category, "apps")
	testing.expect_value(t, len(b.command), 1)
	testing.expect_value(t, b.source, "user")
	testing.expect_value(t, b.file, "/cfg/niri/config.kdl")
	testing.expect(t, b.active)

	// Saturn's Alt+Q wins over the user's.
	b, ok = find_bind(list, "Alt+Q", "user")
	testing.expect(t, ok)
	testing.expect_value(t, b.name, "Close Window")
	testing.expect_value(t, b.category, "windows")
	testing.expect(t, !b.active)
	b, ok = find_bind(list, "Alt+Q", "saturn")
	testing.expect(t, ok)
	testing.expect(t, b.active)
	testing.expect_value(t, b.title, "Launcher")
	testing.expect_value(t, len(b.command), 4)
	testing.expect_value(t, b.command[3], "emit ln_toggle -1")

	b, _ = find_bind(list, "Alt+Shift+1")
	testing.expect_value(t, b.name, "Move Column to Workspace 1")
	testing.expect_value(t, b.category, "workspaces")

	b, _ = find_bind(list, "Alt+T")
	testing.expect_value(t, b.options, "repeat=false")
	testing.expect_value(t, len(b.command), 3)
	testing.expect_value(t, b.command[2], "notify-send 'hi there'")

	b, _ = find_bind(list, "XF86AudioRaiseVolume")
	testing.expect_value(t, b.category, "media")
	testing.expect_value(t, b.options, "allow-when-locked=true")
	testing.expect_value(t, b.name, "Run pamixer -i 5")

	b, _ = find_bind(list, "Alt+WheelScrollDown")
	testing.expect_value(t, b.options, "cooldown-ms=150")

	b, _ = find_bind(list, "Alt+Print")
	testing.expect_value(t, b.category, "screenshots")
	testing.expect_value(t, b.action, "screenshot show-pointer=false")

	b, ok = find_bind(list, "Alt+Shift+E")
	testing.expect(t, ok)
	testing.expect_value(t, b.action, "quit")

	b, _ = find_bind(list, "Alt+R")
	testing.expect_value(t, b.title, "")
	testing.expect_value(t, b.command[2], `echo "raw"`)

	b, _ = find_bind(list, "Ctrl+Alt+Left")
	testing.expect_value(t, b.category, "monitors")
	testing.expect_value(t, b.file, "/cfg/niri/more.kdl")
}

@(test)
test_read_binds_missing_and_early :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	files := fixture_files(#load("testdata/binds/saturn-keybindings.kdl", string), include_saturn = false)
	list := read_binds("/cfg/niri/config.kdl", "/cfg/niri/saturn-keybindings.kdl", files)
	testing.expect_value(t, list.include, "missing")
	b, _ := find_bind(list, "Alt+W", "saturn")
	testing.expect(t, !b.active)
	b, _ = find_bind(list, "Alt+Q", "user")
	testing.expect(t, b.active)

	files = fixture_files(#load("testdata/binds/saturn-keybindings.kdl", string), include_saturn = false)
	files["/cfg/niri/config.kdl"] = `include "saturn-keybindings.kdl"
binds {
    Mod+Q { close-window; }
}`
	list = read_binds("/cfg/niri/config.kdl", "/cfg/niri/saturn-keybindings.kdl", files)
	testing.expect_value(t, list.include, "early")
	testing.expect_value(t, list.mod_key, "Super")
	b, _ = find_bind(list, "Super+Q", "user")
	testing.expect(t, b.active)
}

@(test)
test_format_binds_kdl :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	specs := []model.Bind_Spec{
		{keys = "super+space", title = "Launcher", command = {"pleamar", "--say", "saturn", `emit "x"`}},
		{keys = "Super+W", action = "screenshot show-pointer=false", options = "repeat=false"},
	}
	text, err := format_binds_kdl(specs)
	testing.expect(t, err == nil)
	testing.expectf(t, strings.contains(text, `    Super+space hotkey-overlay-title="Launcher" { spawn "pleamar" "--say" "saturn" "emit \"x\""; }`), "got:\n%s", text)
	testing.expect(t, strings.contains(text, `    Super+W repeat=false { screenshot show-pointer=false; }`))

	// What is written reads back the same.
	files := make(map[string]string, 2)
	files["/c/config.kdl"] = `include "saturn-keybindings.kdl"`
	files["/c/saturn-keybindings.kdl"] = text
	list := read_binds("/c/config.kdl", "/c/saturn-keybindings.kdl", files)
	testing.expect_value(t, len(list.binds), 2)
	testing.expect_value(t, list.binds[0].command[3], `emit "x"`)
	testing.expect_value(t, list.binds[1].action, "screenshot show-pointer=false")

	// An action that would add more to the file than one action is refused,
	// and so are the same keys twice.
	_, err = format_binds_kdl([]model.Bind_Spec{{keys = "Super+Q", action = `quit; } spawn-at-startup "x"; binds {`}})
	testing.expect(t, err != nil)
	_, err = format_binds_kdl([]model.Bind_Spec{{keys = "Super+Q", action = "quit", options = `x { quit; }`}})
	testing.expect(t, err != nil)
	_, err = format_binds_kdl([]model.Bind_Spec{{keys = "Super+Q", action = "quit"}, {keys = "super+q", action = "quit"}})
	testing.expect(t, err != nil)
	_, err = format_binds_kdl([]model.Bind_Spec{{keys = "Super+Q {", action = "quit"}})
	testing.expect(t, err != nil)
}

@(test)
test_kdl_parse :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	nodes, ok := kdl_parse("a 1 \"two\\n\" k=#true { b; /- c; d } // x\n/* y */ e /- skipped kept\n")
	testing.expect(t, ok)
	testing.expect_value(t, len(nodes), 2)
	testing.expect_value(t, nodes[0].name, "a")
	testing.expect_value(t, len(nodes[0].args), 2)
	testing.expect_value(t, nodes[0].args[1].text, "two\n")
	testing.expect_value(t, nodes[0].props[0].value.text, "#true")
	testing.expect_value(t, len(nodes[0].children), 2)
	testing.expect_value(t, nodes[1].name, "e")
	testing.expect_value(t, nodes[1].args[0].text, "kept")

	_, ok = kdl_parse("a { b")
	testing.expect(t, !ok)
	_, ok = kdl_parse("a }")
	testing.expect(t, !ok)
}
