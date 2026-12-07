package hyprland

import "core:testing"

import "../../jsonx"

@(test)
test_parse_monitors :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	v, err := jsonx.parse(#load("testdata/monitors.json", string))
	testing.expect(t, err == nil)
	outputs := parse_monitors(v)

	testing.expect_value(t, len(outputs), 2)
	if len(outputs) != 2 {
		return
	}
	hdmi, dp := outputs[0], outputs[1]
	// transform 1 (90°) swaps width and height.
	testing.expect_value(t, hdmi.name, "HDMI-A-1")
	testing.expect_value(t, hdmi.width, 1080)
	testing.expect_value(t, hdmi.height, 1920)
	testing.expect_value(t, hdmi.is_focused, false)
	// 2560x1440 at scale 1.25 is 2048x1152 logical.
	testing.expect_value(t, dp.name, "DP-1")
	testing.expect_value(t, dp.width, 2048)
	testing.expect_value(t, dp.height, 1152)
	testing.expect_value(t, dp.x, 1920)
	testing.expect_value(t, dp.refresh_rate, 143.998)
	testing.expect_value(t, dp.description, "Example Displays EX27Q 0000")
	testing.expect_value(t, dp.is_focused, true)
}

@(test)
test_parse_workspaces :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	mons, err1 := jsonx.parse(#load("testdata/monitors.json", string))
	v, err2 := jsonx.parse(#load("testdata/workspaces.json", string))
	testing.expect(t, err1 == nil && err2 == nil)
	ws := parse_workspaces(v, mons)

	testing.expect_value(t, len(ws), 4)
	if len(ws) != 4 {
		return
	}
	// Sorted by output, then index; the special workspace has index 0.
	testing.expect_value(t, ws[0].id, "-98")
	testing.expect_value(t, ws[0].index, 0)
	testing.expect_value(t, ws[0].is_active, true)
	testing.expect_value(t, ws[0].is_focused, false)
	testing.expect_value(t, ws[1].id, "2")
	testing.expect_value(t, ws[1].is_active, true)
	testing.expect_value(t, ws[1].is_focused, true)
	testing.expect_value(t, ws[2].id, "5")
	testing.expect_value(t, ws[2].name, "web")
	testing.expect_value(t, ws[2].is_active, false)
	testing.expect_value(t, ws[3].id, "1")
	testing.expect_value(t, ws[3].output, "HDMI-A-1")
	testing.expect_value(t, ws[3].is_active, true)
	testing.expect_value(t, ws[3].is_focused, false)
}

@(test)
test_parse_clients :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	v, err := jsonx.parse(#load("testdata/clients.json", string))
	testing.expect(t, err == nil)
	windows := parse_clients(v, "0x5600000b")

	// The unmapped client is left out.
	testing.expect_value(t, len(windows), 3)
	if len(windows) != 3 {
		return
	}
	testing.expect_value(t, windows[0].id, "0x5600000a")
	testing.expect_value(t, windows[0].app_id, "code")
	testing.expect_value(t, windows[0].workspace_id, "1")
	testing.expect_value(t, windows[0].is_focused, false)
	testing.expect_value(t, windows[1].is_focused, true)
	// fullscreen is a number in newer Hyprland versions and a bool in older ones.
	testing.expect_value(t, windows[1].is_fullscreen, true)
	testing.expect_value(t, windows[2].is_fullscreen, false)
	testing.expect_value(t, windows[2].is_floating, true)
	testing.expect_value(t, windows[2].workspace_id, "-98")
	testing.expect_value(t, windows[2].pid, 2003)
}

@(test)
test_events_and_ids :: proc(t: ^testing.T) {
	testing.expect_value(t, event_name("openwindow>>5600000a,1,kitty,Terminal"), "openwindow")
	testing.expect_value(t, event_name("garbage"), "")
	testing.expect(t, event_is_relevant("workspacev2"))
	testing.expect(t, event_is_relevant("activewindowv2"))
	testing.expect(t, event_is_relevant("windowtitlev2"))
	testing.expect(t, !event_is_relevant("activelayout"))
	testing.expect(t, !event_is_relevant("submap"))

	testing.expect(t, is_address("0x5600000a"))
	testing.expect(t, !is_address("0x"))
	testing.expect(t, !is_address("5600000a"))
	testing.expect(t, !is_address("0x56 ; exec rm"))
}
