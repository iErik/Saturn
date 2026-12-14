package niri

import "core:strings"
import "core:testing"

import "../../jsonx"
import "../../model"

@(test)
test_parse_outputs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	v, err := jsonx.parse(#load("testdata/outputs.json", string))
	testing.expect(t, err == nil)
	outputs := parse_outputs(v, "DP-2")

	// eDP-1 is disabled (no logical geometry) and left out; sorted by x.
	testing.expect_value(t, len(outputs), 2)
	if len(outputs) != 2 {
		return
	}
	hdmi, dp := outputs[0], outputs[1]
	testing.expect_value(t, hdmi.name, "HDMI-A-1")
	testing.expect_value(t, hdmi.description, "Other Corp OC24")
	testing.expect_value(t, hdmi.refresh_rate, 60.0)
	testing.expect_value(t, hdmi.transform, "normal")
	testing.expect_value(t, hdmi.is_focused, false)
	testing.expect_value(t, hdmi.is_primary, true)
	testing.expect_value(t, len(hdmi.modes), 1)

	testing.expect_value(t, dp.name, "DP-2")
	testing.expect_value(t, dp.x, 1920)
	testing.expect_value(t, dp.width, 2048)
	testing.expect_value(t, dp.height, 1152)
	testing.expect_value(t, dp.scale, 1.25)
	testing.expect_value(t, dp.refresh_rate, 143.998)
	testing.expect_value(t, dp.is_focused, true)
	testing.expect_value(t, dp.is_primary, false)
	testing.expect_value(t, len(dp.modes), 2)
	testing.expect_value(t, dp.modes[1].is_current, true)
}

@(test)
test_parse_workspaces :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	v, err := jsonx.parse(#load("testdata/workspaces.json", string))
	testing.expect(t, err == nil)
	ws := parse_workspaces(v)

	testing.expect_value(t, len(ws), 4)
	if len(ws) != 4 {
		return
	}
	// Sorted by output name, then index; a workspace with no output sorts first.
	testing.expect_value(t, ws[0].id, "9")
	testing.expect_value(t, ws[0].output, "")
	testing.expect_value(t, ws[1].id, "3")
	testing.expect_value(t, ws[1].is_focused, true)
	testing.expect_value(t, ws[1].name, "")
	testing.expect_value(t, ws[2].id, "6")
	testing.expect_value(t, ws[2].name, "chat")
	testing.expect_value(t, ws[2].index, 2)
	testing.expect_value(t, ws[2].is_urgent, true)
	testing.expect_value(t, ws[3].output, "HDMI-A-1")
	testing.expect_value(t, ws[3].is_active, true)
}

@(test)
test_parse_windows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	v, err := jsonx.parse(#load("testdata/windows.json", string))
	testing.expect(t, err == nil)
	windows, focused := parse_windows(v)

	testing.expect_value(t, focused, "17")
	testing.expect_value(t, len(windows), 3)
	if len(windows) != 3 {
		return
	}
	testing.expect_value(t, windows[0].title, "Terminal")
	testing.expect_value(t, windows[0].app_id, "kitty")
	testing.expect_value(t, windows[0].workspace_id, "3")
	testing.expect_value(t, windows[0].pid, 1234)
	// Nulls become empty values.
	testing.expect_value(t, windows[1].title, "")
	testing.expect_value(t, windows[1].pid, 0)
	testing.expect_value(t, windows[1].is_floating, true)
	testing.expect_value(t, windows[2].workspace_id, "")
	testing.expect_value(t, windows[2].is_urgent, true)
	// The place in the scrolling layout; floating Windows have none.
	testing.expect_value(t, windows[0].column, 2)
	testing.expect_value(t, windows[0].row, 1)
	testing.expect_value(t, windows[1].column, 0)
	testing.expect_value(t, windows[1].row, 0)
}

@(test)
test_events :: proc(t: ^testing.T) {
	testing.expect_value(t, event_name(`{"WindowClosed":{"id":4}}`), "WindowClosed")
	testing.expect_value(t, event_name(`{"Ok":"Handled"}`), "Ok")
	testing.expect_value(t, event_name(`garbage`), "")

	testing.expect(t, event_is_relevant("WorkspacesChanged"))
	testing.expect(t, event_is_relevant("WorkspaceActivated"))
	testing.expect(t, event_is_relevant("WindowOpenedOrChanged"))
	testing.expect(t, event_is_relevant("WindowFocusChanged"))
	testing.expect(t, event_is_relevant("WindowLayoutsChanged"))
	testing.expect(t, !event_is_relevant("WindowFocusTimestampChanged"))
	testing.expect(t, !event_is_relevant("KeyboardLayoutsChanged"))
	testing.expect(t, !event_is_relevant("Ok"))
}

@(test)
test_format_appearance_kdl :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	out := format_appearance_kdl(model.Compositor_Appearance{
		gaps          = 12,
		corner_radius = 16,
		border_size   = 2,
		border_color  = "#9cc4ff",
		cursor_theme  = "Bibata-Modern-Ice",
		cursor_size   = 24,
	})
	testing.expect(t, strings.contains(out, "gaps 12"))
	testing.expect(t, strings.contains(out, "width 2"))
	testing.expect(t, strings.contains(out, `active-color "#9cc4ff"`))
	testing.expect(t, strings.contains(out, "geometry-corner-radius 16"))
	testing.expect(t, strings.contains(out, `xcursor-theme "Bibata-Modern-Ice"`))
	testing.expect(t, strings.contains(out, "xcursor-size 24"))

	off_border := format_appearance_kdl(model.Compositor_Appearance{
		gaps          = -1,
		corner_radius = -1,
		border_size   = 0,
		cursor_size   = -1,
	})
	testing.expect(t, strings.contains(off_border, "off"))
}

@(test)
test_format_outputs_kdl :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	out := format_outputs_kdl([]model.Output_Config{
		{
			name         = "DP-2",
			has_mode     = true,
			width        = 2560,
			height       = 1440,
			refresh_rate = 143.998,
			scale        = 1.25,
			transform    = "normal",
			has_pos      = true,
			x            = 0,
			y            = 0,
			is_primary   = true,
		},
		{
			name      = "HDMI-A-1",
			transform = "90",
			has_pos   = true,
			x         = 2048,
			y         = 0,
		},
	})
	testing.expect(t, strings.contains(out, "output \"DP-2\" {\n"))
	testing.expect(t, strings.contains(out, `mode "2560x1440@143.998"`))
	testing.expect(t, strings.contains(out, "position x=0 y=0"))
	testing.expect(t, strings.contains(out, "focus-at-startup"))
	testing.expect(t, strings.contains(out, `transform "90"`))
	testing.expect(t, !strings.contains(out, "%!"))
}

@(test)
test_format_output_ipc :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	testing.expect_value(
		t,
		format_output_position_ipc("DP-1", -95, -1080),
		`{"Output":{"output":"DP-1","action":{"Position":{"position":{"Specific":{"x":-95,"y":-1080}}}}}}`,
	)
	testing.expect_value(
		t,
		format_output_mode_ipc("DP-1", 1920, 1080, 60.0),
		`{"Output":{"output":"DP-1","action":{"Mode":{"mode":{"Specific":{"width":1920,"height":1080,"refresh":60.000}}}}}}`,
	)
	testing.expect_value(
		t,
		format_output_scale_ipc("DP-1", 1.25),
		`{"Output":{"output":"DP-1","action":{"Scale":{"scale":{"Specific":1.2500}}}}}`,
	)
	testing.expect_value(
		t,
		format_output_transform_ipc("DP-1", "90"),
		`{"Output":{"output":"DP-1","action":{"Transform":{"transform":"90"}}}}`,
	)
}

@(test)
test_feed_events :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)

	// A line split across reads is kept until its newline arrives.
	dirty, ok := feed_events(&buf, transmute([]u8)string(`{"WindowFocusTimestampChanged":{}}` + "\n" + `{"WindowOpenedOrCh`))
	testing.expect(t, ok)
	testing.expect(t, !dirty)
	testing.expect_value(t, string(buf[:]), `{"WindowOpenedOrCh`)
	dirty, ok = feed_events(&buf, transmute([]u8)string(`anged":{"window":{}}}` + "\n"))
	testing.expect(t, ok)
	testing.expect(t, dirty)
	testing.expect_value(t, len(buf), 0)
}

@(test)
test_feed_events_overflow :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)

	// An unterminated line that grows past the cap breaks the stream.
	_, ok := feed_events(&buf, transmute([]u8)string(`{"WindowsChanged":`), max_line = 32)
	testing.expect(t, ok)
	_, ok = feed_events(&buf, transmute([]u8)string(`{"windows":[1,2,3,4,5]}`), max_line = 32)
	testing.expect(t, !ok)
	testing.expect_value(t, len(buf), 0)

	// So does a complete line longer than the cap arriving in one read, even
	// after lines that fit.
	dirty: bool
	dirty, ok = feed_events(&buf, transmute([]u8)string(`{"WindowClosed":{"id":4}}` + "\n" + `{"WindowsChanged":{"windows":[1,2,3,4,5]}}` + "\n"), max_line = 32)
	testing.expect(t, !ok)
	testing.expect(t, dirty)
	testing.expect_value(t, len(buf), 0)

	// A line exactly at the cap is fine.
	_, ok = feed_events(&buf, transmute([]u8)strings.repeat("x", 32, context.temp_allocator), max_line = 32)
	testing.expect(t, ok)
	_, ok = feed_events(&buf, transmute([]u8)string("\n"), max_line = 32)
	testing.expect(t, ok)
	testing.expect_value(t, len(buf), 0)
	free_all(context.temp_allocator)
}
