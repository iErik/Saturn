package hyprland

import "core:strings"
import "core:testing"

import "../../jsonx"
import "../../model"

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
	testing.expect_value(t, hdmi.transform, "90")
	testing.expect_value(t, hdmi.is_focused, false)
	testing.expect_value(t, hdmi.is_primary, true)
	testing.expect_value(t, len(hdmi.modes), 1)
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

@(test)
test_format_appearance_conf :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	out := format_appearance_conf(model.Compositor_Appearance{
		gaps          = 12,
		corner_radius = 16,
		border_size   = 2,
		border_color  = "#9cc4ff",
		cursor_theme  = "Bibata-Modern-Ice",
		cursor_size   = 24,
	})
	testing.expect(t, strings.contains(out, "gaps_out = 12"))
	testing.expect(t, strings.contains(out, "gaps_in = 6"))
	testing.expect(t, strings.contains(out, "border_size = 2"))
	testing.expect(t, strings.contains(out, "col.active_border = rgb(9cc4ff)"))
	testing.expect(t, strings.contains(out, "rounding = 16"))
	testing.expect(t, strings.contains(out, "env = XCURSOR_THEME,Bibata-Modern-Ice"))
	testing.expect(t, strings.contains(out, "env = XCURSOR_SIZE,24"))

	size_only := format_appearance_conf(model.Compositor_Appearance{
		gaps          = -1,
		corner_radius = -1,
		border_size   = -1,
		cursor_size   = 32,
	})
	testing.expect(t, !strings.contains(size_only, "XCURSOR_THEME"))
	testing.expect(t, strings.contains(size_only, "env = XCURSOR_SIZE,32"))
}

@(test)
test_format_outputs_conf :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	out := format_outputs_conf([]model.Output_Config{
		{
			name         = "DP-1",
			has_mode     = true,
			width        = 2560,
			height       = 1440,
			refresh_rate = 144.0,
			scale        = 1.25,
			transform    = "90",
			has_pos      = true,
			x            = 1920,
			y            = 0,
		},
	})
	testing.expect(t, strings.contains(out, "monitor = DP-1,2560x1440@144.00,1920x0,1.25,transform,1"))
}

@(test)
test_feed_events :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)

	// A line split across reads is kept until its newline arrives.
	dirty, ok := feed_events(&buf, transmute([]u8)string("activelayout>>kb,us\nopenwin"))
	testing.expect(t, ok)
	testing.expect(t, !dirty)
	testing.expect_value(t, string(buf[:]), "openwin")
	dirty, ok = feed_events(&buf, transmute([]u8)string("dow>>5600000a,1,kitty,Terminal\n"))
	testing.expect(t, ok)
	testing.expect(t, dirty)
	testing.expect_value(t, len(buf), 0)
}

@(test)
test_feed_events_overflow :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)

	// An unterminated line that grows past the cap breaks the stream.
	_, ok := feed_events(&buf, transmute([]u8)string("windowtitlev2>>5600000a,"), max_line = 32)
	testing.expect(t, ok)
	_, ok = feed_events(&buf, transmute([]u8)string("a very long title"), max_line = 32)
	testing.expect(t, !ok)
	testing.expect_value(t, len(buf), 0)

	// So does a complete line longer than the cap arriving in one read, even
	// after lines that fit.
	dirty: bool
	dirty, ok = feed_events(&buf, transmute([]u8)string("closewindow>>5600000a\nwindowtitlev2>>5600000a,a very long title\n"), max_line = 32)
	testing.expect(t, !ok)
	testing.expect(t, dirty)
	testing.expect_value(t, len(buf), 0)

	// A line exactly at the cap is fine.
	_, ok = feed_events(&buf, transmute([]u8)string("closewindow>>0123456789abcdef012\n"), max_line = 32)
	testing.expect(t, ok)
	testing.expect_value(t, len(buf), 0)
}
