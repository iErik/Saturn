// Package backend is the one place that knows which Compositor Backends
// exist. Backend is a tagged union; every procedure switches over it without
// #partial, so adding a compositor fails to compile until it is handled here.
package backend

import "core:sys/linux"

import "../model"
import "../protocol"
import "../session"
import "hyprland"
import "niri"

Backend :: union {
	^niri.Niri,
	^hyprland.Hyprland,
}

// create makes the Backend for a detected Session. A nil Backend means the
// daemon runs without a Compositor.
create :: proc(info: session.Session_Info) -> Backend {
	switch info.compositor {
	case .None:
		return nil
	case .Niri:
		return niri.create(info.endpoint)
	case .Hyprland:
		return hyprland.create(info.endpoint)
	}
	return nil
}

destroy :: proc(b: Backend) {
	switch v in b {
	case ^niri.Niri:         niri.destroy(v)
	case ^hyprland.Hyprland: hyprland.destroy(v)
	}
}

kind :: proc(b: Backend) -> model.Compositor_Kind {
	switch _ in b {
	case ^niri.Niri:         return .Niri
	case ^hyprland.Hyprland: return .Hyprland
	}
	return .None
}

// refresh queries the whole Compositor Model; the result is allocated with
// allocator.
refresh :: proc(b: Backend, allocator := context.allocator) -> (model.Compositor_State, Maybe(protocol.Error)) {
	switch v in b {
	case ^niri.Niri:         return niri.refresh(v, allocator)
	case ^hyprland.Hyprland: return hyprland.refresh(v, allocator)
	}
	return {}, no_compositor()
}

version :: proc(b: Backend, allocator := context.allocator) -> string {
	switch v in b {
	case ^niri.Niri:         return niri.version(v, allocator)
	case ^hyprland.Hyprland: return hyprland.version(v, allocator)
	}
	return ""
}

start_events :: proc(b: Backend) -> Maybe(protocol.Error) {
	switch v in b {
	case ^niri.Niri:         return niri.start_events(v)
	case ^hyprland.Hyprland: return hyprland.start_events(v)
	}
	return no_compositor()
}

event_fd :: proc(b: Backend) -> linux.Fd {
	switch v in b {
	case ^niri.Niri:         return niri.event_fd(v)
	case ^hyprland.Hyprland: return hyprland.event_fd(v)
	}
	return -1
}

// on_readable drains the event connection. dirty means the Compositor Model
// may have changed; alive is false once the Compositor closed the connection.
// An event line too long to keep is dropped by the Backend (eventlines), which
// reports dirty so the whole Compositor Model is reloaded; that ends nothing.
on_readable :: proc(b: Backend) -> (dirty: bool, alive: bool) {
	switch v in b {
	case ^niri.Niri:         return niri.on_readable(v)
	case ^hyprland.Hyprland: return hyprland.on_readable(v)
	}
	return false, false
}

focus_window :: proc(b: Backend, id: string) -> Maybe(protocol.Error) {
	switch v in b {
	case ^niri.Niri:         return niri.focus_window(v, id)
	case ^hyprland.Hyprland: return hyprland.focus_window(v, id)
	}
	return no_compositor()
}

close_window :: proc(b: Backend, id: string) -> Maybe(protocol.Error) {
	switch v in b {
	case ^niri.Niri:         return niri.close_window(v, id)
	case ^hyprland.Hyprland: return hyprland.close_window(v, id)
	}
	return no_compositor()
}

activate_workspace :: proc(b: Backend, id: string) -> Maybe(protocol.Error) {
	switch v in b {
	case ^niri.Niri:         return niri.activate_workspace(v, id)
	case ^hyprland.Hyprland: return hyprland.activate_workspace(v, id)
	}
	return no_compositor()
}

set_appearance :: proc(b: Backend, app: model.Compositor_Appearance, allocator := context.allocator) -> (model.Compositor_Appearance_Result, Maybe(protocol.Error)) {
	switch v in b {
	case ^niri.Niri:         return niri.set_appearance(v, app, allocator)
	case ^hyprland.Hyprland: return hyprland.set_appearance(v, app, allocator)
	}
	return {}, no_compositor()
}

configure_outputs :: proc(b: Backend, configs: []model.Output_Config, allocator := context.allocator) -> (model.Outputs_Configure_Result, Maybe(protocol.Error)) {
	switch v in b {
	case ^niri.Niri:         return niri.configure_outputs(v, configs, allocator)
	case ^hyprland.Hyprland: return hyprland.configure_outputs(v, configs, allocator)
	}
	return {}, no_compositor()
}

list_binds :: proc(b: Backend, allocator := context.allocator) -> (model.Binds_List, Maybe(protocol.Error)) {
	switch v in b {
	case ^niri.Niri:         return niri.list_binds(v, allocator)
	case ^hyprland.Hyprland: return hyprland.list_binds(v, allocator)
	}
	return {}, no_compositor()
}

set_binds :: proc(b: Backend, specs: []model.Bind_Spec, allocator := context.allocator) -> (model.Binds_List, Maybe(protocol.Error)) {
	switch v in b {
	case ^niri.Niri:         return niri.set_binds(v, specs, allocator)
	case ^hyprland.Hyprland: return hyprland.set_binds(v, specs, allocator)
	}
	return {}, no_compositor()
}

@(private)
no_compositor :: proc() -> protocol.Error {
	return protocol.make_error(.No_Compositor, "no compositor detected")
}
