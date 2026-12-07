// Package session works out which Compositor the current Session runs and
// where its IPC endpoint is.
package session

import "core:os"
import "core:slice"
import "core:strings"

import "../model"

Detection_Source :: enum {
	Override,    // --compositor on the command line
	Environment, // the compositor's own environment variable
	Discovery,   // found by scanning $XDG_RUNTIME_DIR
	None,        // no Compositor found
}

source_name :: proc(source: Detection_Source) -> string {
	switch source {
	case .Override:    return "override"
	case .Environment: return "environment"
	case .Discovery:   return "discovery"
	case .None:        return "none"
	}
	return "none"
}

Session_Info :: struct {
	compositor:      model.Compositor_Kind,
	source:          Detection_Source,
	// Niri: the IPC socket path. Hyprland: the instance directory holding
	// .socket.sock and .socket2.sock. "" when no Compositor was found.
	endpoint:        string,
	// Hyprland instance signature; "" for other compositors.
	instance:        string,
	desktop:         string, // $XDG_CURRENT_DESKTOP
	session_type:    string, // $XDG_SESSION_TYPE
	wayland_display: string, // $WAYLAND_DISPLAY
}

// Env is everything detect looks at. gather_env fills it from the real
// process environment; tests build it by hand.
Env :: struct {
	hyprland_signature:  string,
	niri_socket:         string,
	xdg_current_desktop: string,
	xdg_session_type:    string,
	wayland_display:     string,
	xdg_runtime_dir:     string,
	// File names directly inside $XDG_RUNTIME_DIR.
	runtime_entries:     []string,
	// Directory names inside $XDG_RUNTIME_DIR/hypr that hold a .socket.sock.
	hypr_instances:      []string,
}

// detect decides which Compositor is running. The order is: an explicit
// override, the compositor's environment variable (Hyprland, then Niri), then
// sockets found in $XDG_RUNTIME_DIR, preferring the one $XDG_CURRENT_DESKTOP
// names.
detect :: proc(env: Env, override: Maybe(model.Compositor_Kind), allocator := context.allocator) -> Session_Info {
	info := Session_Info{
		compositor      = .None,
		source          = .None,
		desktop         = strings.clone(env.xdg_current_desktop, allocator),
		session_type    = strings.clone(env.xdg_session_type, allocator),
		wayland_display = strings.clone(env.wayland_display, allocator),
	}

	if kind, has_override := override.?; has_override {
		info.source = .Override
		switch kind {
		case .None:
			// Run without a Compositor, whatever the environment says.
		case .Niri:
			endpoint, found := niri_endpoint(env, allocator)
			if found {
				info.compositor = .Niri
				info.endpoint = endpoint
			}
		case .Hyprland:
			endpoint, instance, found := hyprland_endpoint(env, allocator)
			if found {
				info.compositor = .Hyprland
				info.endpoint = endpoint
				info.instance = instance
			}
		}
		return info
	}

	if env.hyprland_signature != "" && env.xdg_runtime_dir != "" {
		info.compositor = .Hyprland
		info.source = .Environment
		info.instance = strings.clone(env.hyprland_signature, allocator)
		info.endpoint = hypr_dir(env.xdg_runtime_dir, env.hyprland_signature, allocator)
		return info
	}
	if env.niri_socket != "" {
		info.compositor = .Niri
		info.source = .Environment
		info.endpoint = strings.clone(env.niri_socket, allocator)
		return info
	}

	// Discovery: try the compositor $XDG_CURRENT_DESKTOP names first.
	desktop := strings.to_lower(env.xdg_current_desktop, context.temp_allocator)
	order := [2]model.Compositor_Kind{.Niri, .Hyprland}
	if strings.contains(desktop, "hyprland") {
		order = {.Hyprland, .Niri}
	}
	for kind in order {
		#partial switch kind {
		case .Niri:
			if endpoint, found := discover_niri(env, allocator); found {
				info.compositor = .Niri
				info.source = .Discovery
				info.endpoint = endpoint
				return info
			}
		case .Hyprland:
			if endpoint, instance, found := discover_hyprland(env, allocator); found {
				info.compositor = .Hyprland
				info.source = .Discovery
				info.endpoint = endpoint
				info.instance = instance
				return info
			}
		}
	}
	return info
}

@(private)
niri_endpoint :: proc(env: Env, allocator := context.allocator) -> (string, bool) {
	if env.niri_socket != "" {
		return strings.clone(env.niri_socket, allocator), true
	}
	return discover_niri(env, allocator)
}

@(private)
hyprland_endpoint :: proc(env: Env, allocator := context.allocator) -> (endpoint, instance: string, found: bool) {
	if env.hyprland_signature != "" && env.xdg_runtime_dir != "" {
		return hypr_dir(env.xdg_runtime_dir, env.hyprland_signature, allocator), strings.clone(env.hyprland_signature, allocator), true
	}
	return discover_hyprland(env, allocator)
}

// discover_niri looks for niri.<display>.<pid>.sock in the runtime dir,
// preferring the one for $WAYLAND_DISPLAY.
@(private)
discover_niri :: proc(env: Env, allocator := context.allocator) -> (string, bool) {
	if env.xdg_runtime_dir == "" {
		return "", false
	}
	candidates := make([dynamic]string, 0, 4, context.temp_allocator)
	for name in env.runtime_entries {
		if strings.has_prefix(name, "niri.") && strings.has_suffix(name, ".sock") {
			append(&candidates, name)
		}
	}
	if len(candidates) == 0 {
		return "", false
	}
	slice.sort(candidates[:])
	chosen := candidates[len(candidates) - 1]
	if env.wayland_display != "" {
		want := strings.concatenate({"niri.", env.wayland_display, "."}, context.temp_allocator)
		for name in candidates {
			if strings.has_prefix(name, want) {
				chosen = name
				break
			}
		}
	}
	return join_path(env.xdg_runtime_dir, chosen, allocator), true
}

@(private)
discover_hyprland :: proc(env: Env, allocator := context.allocator) -> (endpoint, instance: string, found: bool) {
	if env.xdg_runtime_dir == "" || len(env.hypr_instances) == 0 {
		return "", "", false
	}
	sorted := slice.clone(env.hypr_instances, context.temp_allocator)
	slice.sort(sorted)
	sig := sorted[len(sorted) - 1]
	return hypr_dir(env.xdg_runtime_dir, sig, allocator), strings.clone(sig, allocator), true
}

@(private)
hypr_dir :: proc(runtime_dir, signature: string, allocator := context.allocator) -> string {
	return strings.concatenate({strings.trim_right(runtime_dir, "/"), "/hypr/", signature}, allocator)
}

@(private)
join_path :: proc(dir, name: string, allocator := context.allocator) -> string {
	return strings.concatenate({strings.trim_right(dir, "/"), "/", name}, allocator)
}

// gather_env reads the process environment and lists $XDG_RUNTIME_DIR.
gather_env :: proc(allocator := context.allocator) -> Env {
	env := Env{
		hyprland_signature  = os.get_env("HYPRLAND_INSTANCE_SIGNATURE", allocator),
		niri_socket         = os.get_env("NIRI_SOCKET", allocator),
		xdg_current_desktop = os.get_env("XDG_CURRENT_DESKTOP", allocator),
		xdg_session_type    = os.get_env("XDG_SESSION_TYPE", allocator),
		wayland_display     = os.get_env("WAYLAND_DISPLAY", allocator),
		xdg_runtime_dir     = os.get_env("XDG_RUNTIME_DIR", allocator),
	}
	if env.xdg_runtime_dir == "" {
		return env
	}

	entries := make([dynamic]string, 0, 32, allocator)
	if infos, err := os.read_all_directory_by_path(env.xdg_runtime_dir, context.temp_allocator); err == nil {
		for fi in infos {
			append(&entries, strings.clone(fi.name, allocator))
		}
	}
	env.runtime_entries = entries[:]

	instances := make([dynamic]string, 0, 2, allocator)
	hypr_root := join_path(env.xdg_runtime_dir, "hypr", context.temp_allocator)
	if infos, err := os.read_all_directory_by_path(hypr_root, context.temp_allocator); err == nil {
		for fi in infos {
			sock := strings.concatenate({fi.fullpath, "/.socket.sock"}, context.temp_allocator)
			if os.exists(sock) {
				append(&instances, strings.clone(fi.name, allocator))
			}
		}
	}
	env.hypr_instances = instances[:]
	return env
}
