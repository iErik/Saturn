package hyprland

import "core:strings"
import "core:testing"

import "../../jsonx"
import "../../model"

@(test)
test_parse_binds :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	live, err := jsonx.parse(#load("testdata/binds.json", string))
	testing.expect(t, err == nil)
	list := parse_binds(
		live,
		#load("testdata/saturn-keybindings.conf", string),
		#load("testdata/hyprland.conf", string),
		"/c/hypr/hyprland.conf",
		"/c/hypr/saturn-keybindings.conf",
	)
	testing.expect_value(t, list.include, "last")
	// 7 live, one in a submap left out; Saturn's Super+W isn't loaded.
	testing.expect_value(t, len(list.binds), 7)

	q := list.binds[0]
	testing.expect_value(t, q.keys, "Super+Q")
	testing.expect_value(t, q.name, "Close Window")
	testing.expect_value(t, q.category, "windows")
	testing.expect_value(t, q.source, "user")
	testing.expect(t, q.active)

	ret := list.binds[1]
	testing.expect_value(t, ret.name, "Open a Terminal")
	testing.expect_value(t, ret.category, "apps")
	testing.expect_value(t, ret.command[2], "kitty")

	vol := list.binds[2]
	testing.expect_value(t, vol.keys, "XF86AudioRaiseVolume")
	testing.expect_value(t, vol.options, "le")
	testing.expect_value(t, vol.category, "media")

	testing.expect_value(t, list.binds[3].keys, "Super+Shift+1")
	testing.expect_value(t, list.binds[3].name, "Move to Workspace 1")
	testing.expect_value(t, list.binds[4].keys, "Super+WheelScrollDown")
	testing.expect_value(t, list.binds[4].category, "workspaces")

	launcher := list.binds[5]
	testing.expect_value(t, launcher.keys, "Super+Space")
	testing.expect_value(t, launcher.source, "saturn")
	testing.expect_value(t, launcher.file, "/c/hypr/saturn-keybindings.conf")

	w := list.binds[6]
	testing.expect_value(t, w.keys, "Super+W")
	testing.expect_value(t, w.source, "saturn")
	testing.expect(t, !w.active)

	early := parse_binds(live, "", "source = saturn-keybindings.conf\nbind = SUPER, Q, killactive,\n", "", "")
	testing.expect_value(t, early.include, "early")
	missing := parse_binds(live, "", "bind = SUPER, Q, killactive,\n", "", "")
	testing.expect_value(t, missing.include, "missing")
}

@(test)
test_format_binds_conf :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	text, err := format_binds_conf([]model.Bind_Spec{
		{keys = "Super+Space", title = "Launcher, Saturn's", command = {"pleamar", "--say", "saturn", "emit ln_toggle -1"}},
		{keys = "Super+Shift+WheelScrollDown", action = "workspace, e+1", options = "e"},
		{keys = "XF86AudioMute", action = "exec, pamixer -t"},
	})
	testing.expect(t, err == nil)
	testing.expect(t, strings.contains(text, "unbind = SUPER, Space\nbindd = SUPER, Space, Launcher Saturn's, exec, pleamar --say saturn 'emit ln_toggle -1'\n"))
	testing.expect(t, strings.contains(text, "unbind = SUPER SHIFT, mouse_down\nbinde = SUPER SHIFT, mouse_down, workspace, e+1\n"))
	testing.expect(t, strings.contains(text, "bind = , XF86AudioMute, exec, pamixer -t\n"))

	_, err = format_binds_conf([]model.Bind_Spec{{keys = "Super+Q", action = "exec, a\nexec-once = b"}})
	testing.expect(t, err != nil)
	_, err = format_binds_conf([]model.Bind_Spec{{keys = "Super+Q", action = "killactive", options = "x"}})
	testing.expect(t, err != nil)
}
