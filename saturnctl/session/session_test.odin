package session

import "core:testing"

import "../model"

@(test)
test_detect :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	Case :: struct {
		name:     string,
		env:      Env,
		override: Maybe(model.Compositor_Kind),
		kind:     model.Compositor_Kind,
		source:   Detection_Source,
		endpoint: string,
	}
	RT :: "/run/user/1000"
	cases := []Case{
		{
			name = "hyprland from environment",
			env = {hyprland_signature = "abc_123", xdg_runtime_dir = RT},
			kind = .Hyprland, source = .Environment, endpoint = RT + "/hypr/abc_123",
		},
		{
			name = "niri from environment",
			env = {niri_socket = RT + "/niri.wayland-1.42.sock", xdg_runtime_dir = RT},
			kind = .Niri, source = .Environment, endpoint = RT + "/niri.wayland-1.42.sock",
		},
		{
			name = "hyprland signature wins over niri socket",
			env = {hyprland_signature = "sig", niri_socket = "/x/niri.sock", xdg_runtime_dir = RT},
			kind = .Hyprland, source = .Environment, endpoint = RT + "/hypr/sig",
		},
		{
			name = "niri discovered, matching WAYLAND_DISPLAY preferred",
			env = {
				xdg_runtime_dir = RT, wayland_display = "wayland-1",
				runtime_entries = {"bus", "niri.wayland-2.99.sock", "niri.wayland-1.10.sock", "pipewire-0"},
			},
			kind = .Niri, source = .Discovery, endpoint = RT + "/niri.wayland-1.10.sock",
		},
		{
			name = "hyprland discovered",
			env = {xdg_runtime_dir = RT, hypr_instances = {"sig_a"}},
			kind = .Hyprland, source = .Discovery, endpoint = RT + "/hypr/sig_a",
		},
		{
			name = "XDG_CURRENT_DESKTOP picks hyprland when both are discoverable",
			env = {
				xdg_runtime_dir = RT, xdg_current_desktop = "Hyprland",
				runtime_entries = {"niri.wayland-1.10.sock"}, hypr_instances = {"sig_a"},
			},
			kind = .Hyprland, source = .Discovery, endpoint = RT + "/hypr/sig_a",
		},
		{
			name = "niri preferred in discovery by default",
			env = {
				xdg_runtime_dir = RT,
				runtime_entries = {"niri.wayland-1.10.sock"}, hypr_instances = {"sig_a"},
			},
			kind = .Niri, source = .Discovery, endpoint = RT + "/niri.wayland-1.10.sock",
		},
		{
			name = "nothing found",
			env = {xdg_runtime_dir = RT, runtime_entries = {"bus"}},
			kind = .None, source = .None, endpoint = "",
		},
		{
			name = "override none ignores environment",
			env = {niri_socket = "/x/niri.sock"},
			override = model.Compositor_Kind.None,
			kind = .None, source = .Override, endpoint = "",
		},
		{
			name = "override niri uses discovery when NIRI_SOCKET is unset",
			env = {hyprland_signature = "sig", xdg_runtime_dir = RT, runtime_entries = {"niri.wayland-1.10.sock"}},
			override = model.Compositor_Kind.Niri,
			kind = .Niri, source = .Override, endpoint = RT + "/niri.wayland-1.10.sock",
		},
		{
			name = "override for a compositor that is not running",
			env = {xdg_runtime_dir = RT},
			override = model.Compositor_Kind.Hyprland,
			kind = .None, source = .Override, endpoint = "",
		},
	}

	for c in cases {
		info := detect(c.env, c.override)
		testing.expectf(t, info.compositor == c.kind, "%s: compositor %v, want %v", c.name, info.compositor, c.kind)
		testing.expectf(t, info.source == c.source, "%s: source %v, want %v", c.name, info.source, c.source)
		testing.expectf(t, info.endpoint == c.endpoint, "%s: endpoint %q, want %q", c.name, info.endpoint, c.endpoint)
	}
}
