// Windows as the shell sees them: generational handles, their events, configuring and
// closing them, and the surfaces that make up a window's picture.
package wayland

import "packages:wl"

// ---------------------------------------------------------------------------- windows (engine API)

@(private)
window_alloc :: proc(t: ^Toplevel) -> Window {
	index: u32
	if len(comp.window_free) > 0 {
		index = pop(&comp.window_free)
	} else {
		append(&comp.windows, Window_Slot{})
		index = u32(len(comp.windows) - 1)
	}
	slot := &comp.windows[index]
	slot.gen += 1
	slot.toplevel = t
	comp.windows_opened += 1
	return {index, slot.gen}
}

@(private)
window_free :: proc(w: Window) {
	slot := &comp.windows[w.index]
	slot.toplevel = nil
	append(&comp.window_free, w.index)
}

push_window_event :: proc(kind: Window_Event_Kind, w: Window) {
	append(&comp.events, Window_Event{kind, w})
}

window_toplevel :: proc(w: Window) -> ^Toplevel {
	if w.gen == 0 || int(w.index) >= len(comp.windows) do return nil
	slot := &comp.windows[w.index]
	if slot.gen != w.gen do return nil
	return slot.toplevel
}

window_alive :: proc(w: Window) -> bool {
	return window_toplevel(w) != nil
}

// Tells the client what size to be. (0, 0) lets the client choose.
window_configure :: proc(w: Window, size: [2]i32) {
	t := window_toplevel(w)
	if t == nil do return
	t.size = size
	toplevel_send_configure(t)
}

// The engine's decision on a window's state (sent to the client with its next size).
window_set_state :: proc(w: Window, fullscreen, floating: bool) {
	t := window_toplevel(w)
	if t == nil do return
	t.fullscreen, t.floating = fullscreen, floating
}

Window_Hints :: struct {
	want_fullscreen, want_maximized: bool,
	resize_edges:     u32,
	min_size, max_size: [2]i32,
	parent:           Window,
}

window_hints :: proc(w: Window) -> Window_Hints {
	t := window_toplevel(w)
	if t == nil do return {}
	return {t.want_fullscreen, t.want_maximized, t.resize_edges, t.min_size, t.max_size, t.parent}
}

window_close :: proc(w: Window) {
	t := window_toplevel(w)
	if t != nil do wl.xdg_toplevel_send_close(t.resource)
}

window_title :: proc(w: Window) -> string {
	t := window_toplevel(w)
	return t.title if t != nil else ""
}

window_app_id :: proc(w: Window) -> string {
	t := window_toplevel(w)
	return t.app_id if t != nil else ""
}

window_is_mapped :: proc(w: Window) -> bool {
	t := window_toplevel(w)
	return t != nil && t.mapped
}

// Window geometry size in pixels (what the screen quad should show).
window_size :: proc(w: Window) -> [2]i32 {
	t := window_toplevel(w)
	if t == nil || t.xdg == nil do return {}
	return t.xdg.geometry.zw
}

// Flattens a window's surface tree (toplevel, subsurfaces, popups) into draw order.
window_items :: proc(w: Window, out: ^[dynamic]Surface_Item) {
	t := window_toplevel(w)
	if t == nil || t.xdg == nil || t.xdg.surface == nil do return
	geo := t.xdg.geometry
	collect_xdg(t.xdg, {-geo.x, -geo.y}, 0, out)
}

@(private = "file")
collect_xdg :: proc(x: ^Xdg_Surface, origin: [2]i32, layer: int, out: ^[dynamic]Surface_Item) {
	if x.surface == nil do return
	geo := x.geometry
	clip := [4]i32{origin.x + geo.x, origin.y + geo.y, geo.z, geo.w}
	collect_surface(x.surface, origin, clip, layer, out)
	for p in x.popups {
		if p.xdg == nil || p.xdg.surface == nil || !p.xdg.surface.has_buffer do continue
		pg := p.xdg.geometry
		popup_origin := [2]i32{clip.x + p.position.x - pg.x, clip.y + p.position.y - pg.y}
		collect_xdg(p.xdg, popup_origin, layer + 1, out)
	}
}

// A surface and its subsurfaces, bottom to top (children may be stacked below it).
@(private = "file")
collect_surface :: proc(s: ^Surface, origin: [2]i32, clip: [4]i32, layer: int, out: ^[dynamic]Surface_Item, depth := 0) {
	if depth > 32 do return
	if len(s.stack) == 0 {
		collect_one(s, origin, clip, layer, out)
		for child in s.children {
			if child.surface != nil do collect_surface(child.surface, origin + child.position, clip, layer, out, depth + 1)
		}
		return
	}
	for entry in s.stack {
		if entry == nil {
			collect_one(s, origin, clip, layer, out)
		} else if entry.surface != nil {
			collect_surface(entry.surface, origin + entry.position, clip, layer, out, depth + 1)
		}
	}
}

@(private = "file")
collect_one :: proc(s: ^Surface, origin: [2]i32, clip: [4]i32, layer: int, out: ^[dynamic]Surface_Item) {
	if !s.has_buffer do return
	x0 := max(origin.x, clip.x)
	y0 := max(origin.y, clip.y)
	x1 := min(origin.x + s.size.x, clip.x + clip.z)
	y1 := min(origin.y + s.size.y, clip.y + clip.w)
	if x1 > x0 && y1 > y0 {
		sw, sh := f32(s.size.x), f32(s.size.y)
		append(out, Surface_Item {
			surface = s,
			origin  = origin,
			rect    = {f32(x0), f32(y0), f32(x1 - x0), f32(y1 - y0)},
			uv      = {
				s.uv_base[0] + f32(x0 - origin.x) / sw * s.uv_base[2],
				s.uv_base[1] + f32(y0 - origin.y) / sh * s.uv_base[3],
				f32(x1 - x0) / sw * s.uv_base[2],
				f32(y1 - y0) / sh * s.uv_base[3],
			},
			texture = s.texture,
			layer   = layer,
		})
	}
}

// A surface and its subsurfaces at `origin` (output pixels), unclipped.
surface_items :: proc(s: ^Surface, origin: [2]i32, out: ^[dynamic]Surface_Item) {
	collect_surface(s, origin, {-(1 << 20), -(1 << 20), 1 << 21, 1 << 21}, 0, out)
}

// A layer surface's tree and its popups, in output pixels.
layer_items :: proc(l: ^Layer_Surface, out: ^[dynamic]Surface_Item) {
	s := l.surface
	if s == nil do return
	unclipped := [4]i32{-(1 << 20), -(1 << 20), 1 << 21, 1 << 21}
	collect_surface(s, l.pos, unclipped, 0, out)
	for p in l.popups {
		if p.xdg == nil || p.xdg.surface == nil || !p.xdg.surface.has_buffer do continue
		pg := p.xdg.geometry
		collect_xdg(p.xdg, l.pos + p.position - pg.xy, 1, out)
	}
}
