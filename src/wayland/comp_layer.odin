// wlr-layer-shell: surfaces pinned to the output's edges in layers (launchers, bars,
// notifications, wallpapers). The compositor places them from their anchors, size and
// margins; bars with an exclusive zone shrink the area windows tile into.
package wayland

import "wc:base"

import "core:strings"
import "packages:wl"

Layer :: enum u32 {
	Background = 0,
	Bottom     = 1,
	Top        = 2,
	Overlay    = 3,
}

ANCHOR_TOP    :: 1
ANCHOR_BOTTOM :: 2
ANCHOR_LEFT   :: 4
ANCHOR_RIGHT  :: 8

Layer_Surface :: struct {
	resource:     ^wl.Resource,
	surface:      ^Surface,
	layer:        Layer,
	namespace:    string,
	// requested (double-buffered by the client's commit)
	size:         [2]i32,
	anchor:       u32,
	exclusive:    i32,
	margin:       [4]i32, // top, right, bottom, left
	keyboard:     u32,    // 0 none, 1 exclusive, 2 on demand
	// placed by the compositor
	pos:          [2]i32,
	actual:       [2]i32,
	configured:   bool,
	sent:         [2]i32,
	mapped:       bool,
	popups:       [dynamic]^Popup, // menus opened from it (get_popup)
}

// ---------------------------------------------------------------------------- arrangement

// Places every layer surface on the output and works out the exclusive zones
// (comp.exclusive: top, right, bottom, left).
layers_arrange :: proc() {
	W, H := comp.output_size.x, comp.output_size.y
	comp.exclusive = {}
	for l in comp.layers {
		m := l.margin
		w, h := l.size.x, l.size.y
		horiz := l.anchor & (ANCHOR_LEFT | ANCHOR_RIGHT) == (ANCHOR_LEFT | ANCHOR_RIGHT)
		vert := l.anchor & (ANCHOR_TOP | ANCHOR_BOTTOM) == (ANCHOR_TOP | ANCHOR_BOTTOM)
		if w == 0 do w = W - m[1] - m[3]
		if h == 0 do h = H - m[0] - m[2]
		w, h = max(w, 1), max(h, 1)
		x, y: i32
		switch {
		case horiz:                       x = m[3] + (W - m[1] - m[3] - w) / 2
		case l.anchor & ANCHOR_LEFT != 0:  x = m[3]
		case l.anchor & ANCHOR_RIGHT != 0: x = W - w - m[1]
		case:                             x = (W - w) / 2
		}
		switch {
		case vert:                         y = m[0] + (H - m[0] - m[2] - h) / 2
		case l.anchor & ANCHOR_TOP != 0:    y = m[0]
		case l.anchor & ANCHOR_BOTTOM != 0: y = H - h - m[2]
		case:                              y = (H - h) / 2
		}
		l.pos, l.actual = {x, y}, {w, h}
		// An exclusive zone applies to the single edge the surface is anchored to (alone,
		// or together with both perpendicular edges).
		if l.exclusive > 0 && l.mapped {
			a := l.anchor
			zone := l.exclusive
			switch {
			case a == ANCHOR_TOP || a == ANCHOR_TOP | ANCHOR_LEFT | ANCHOR_RIGHT:
				comp.exclusive[0] = max(comp.exclusive[0], zone + m[0])
			case a == ANCHOR_BOTTOM || a == ANCHOR_BOTTOM | ANCHOR_LEFT | ANCHOR_RIGHT:
				comp.exclusive[2] = max(comp.exclusive[2], zone + m[2])
			case a == ANCHOR_LEFT || a == ANCHOR_LEFT | ANCHOR_TOP | ANCHOR_BOTTOM:
				comp.exclusive[3] = max(comp.exclusive[3], zone + m[3])
			case a == ANCHOR_RIGHT || a == ANCHOR_RIGHT | ANCHOR_TOP | ANCHOR_BOTTOM:
				comp.exclusive[1] = max(comp.exclusive[1], zone + m[1])
			}
		}
		if l.configured && l.sent != l.actual {
			l.sent = l.actual
			wl.zwlr_layer_surface_v1_send_configure(l.resource, comp_next_serial(), u32(w), u32(h))
		}
	}
}

// Called from surface_commit for surfaces with the layer role.
layer_surface_commit :: proc(s: ^Surface) {
	l := layer_of(s)
	if l == nil do return
	if !l.configured {
		// the initial commit: answer with a size
		l.configured = true
		layers_arrange()
		l.sent = l.actual
		wl.zwlr_layer_surface_v1_send_configure(l.resource, comp_next_serial(), u32(l.actual.x), u32(l.actual.y))
		return
	}
	was := l.mapped
	l.mapped = s.has_buffer
	layers_arrange()
	if l.mapped && !was && l.keyboard == 1 && l.layer >= .Top {
		keyboard_enter(s) // a launcher wants the keys
	} else if !l.mapped && was {
		layer_release_keyboard(s)
	}
}

@(private = "file")
layer_release_keyboard :: proc(s: ^Surface) {
	if comp.seat.keyboard_focus != s do return
	t := window_toplevel(comp.seat.focused_window)
	keyboard_enter(t.xdg.surface if t != nil && t.xdg != nil else nil)
}

layer_of :: proc(s: ^Surface) -> ^Layer_Surface {
	for l in comp.layers do if l.surface == s do return l
	return nil
}

// The topmost surface of a mapped layer surface (its subsurfaces and popups included)
// under an output pixel in the given layers, and the point in that surface's coordinates.
layer_at :: proc(p: [2]f64, lo, hi: Layer) -> (^Surface, [2]f64) {
	items := make([dynamic]Surface_Item, context.temp_allocator)
	#reverse for l in comp.layers {
		if !l.mapped || l.layer < lo || l.layer > hi do continue
		clear(&items)
		layer_items(l, &items)
		#reverse for it in items {
			r := it.rect
			if p.x < f64(r.x) || p.y < f64(r.y) || p.x >= f64(r.x + r.z) || p.y >= f64(r.y + r.w) do continue
			local := p - {f64(it.origin.x), f64(it.origin.y)}
			if !surface_accepts_input((^Surface)(it.surface), local) do continue
			return (^Surface)(it.surface), local
		}
	}
	return nil, {}
}

// ---------------------------------------------------------------------------- requests

@(private = "file")
layer_from :: proc "contextless" (r: ^wl.Resource) -> ^Layer_Surface {
	return (^Layer_Surface)(wl.resource_get_user_data(r))
}

@(private = "file")
layer_surface_impl := wl.Zwlr_Layer_Surface_V1_Requests {
	set_size = proc "c" (client: ^wl.Client, resource: ^wl.Resource, width, height: u32) {
		if l := layer_from(resource); l != nil do l.size = {i32(min(width, 16384)), i32(min(height, 16384))}
	},
	set_anchor = proc "c" (client: ^wl.Client, resource: ^wl.Resource, anchor: u32) {
		if l := layer_from(resource); l != nil do l.anchor = anchor & 15
	},
	set_exclusive_zone = proc "c" (client: ^wl.Client, resource: ^wl.Resource, zone: i32) {
		if l := layer_from(resource); l != nil do l.exclusive = zone
	},
	set_margin = proc "c" (client: ^wl.Client, resource: ^wl.Resource, top, right, bottom, left: i32) {
		if l := layer_from(resource); l != nil do l.margin = {top, right, bottom, left}
	},
	set_keyboard_interactivity = proc "c" (client: ^wl.Client, resource: ^wl.Resource, k: u32) {
		if l := layer_from(resource); l != nil do l.keyboard = min(k, 2)
	},
	get_popup = proc "c" (client: ^wl.Client, resource: ^wl.Resource, popup: ^wl.Resource) {
		context = base.g_context
		if l := layer_from(resource); l != nil do layer_popup_attach(l, popup)
	},
	ack_configure = proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32) {},
	destroy = req_destroy,
	set_layer = proc "c" (client: ^wl.Client, resource: ^wl.Resource, layer: u32) {
		if l := layer_from(resource); l != nil do l.layer = Layer(min(layer, 3))
	},
	set_exclusive_edge = proc "c" (client: ^wl.Client, resource: ^wl.Resource, edge: u32) {},
}

@(private = "file")
layer_surface_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	l := layer_from(resource)
	if l == nil do return
	for x, i in comp.layers {
		if x == l {
			ordered_remove(&comp.layers, i)
			break
		}
	}
	if l.surface != nil {
		layer_release_keyboard(l.surface)
		l.surface.role = .None
	}
	for p in l.popups do p.parent_layer = nil
	delete(l.popups)
	delete(l.namespace)
	free(l)
	layers_arrange()
}

// The wl_surface went away first: forget it.
layer_surface_gone :: proc(s: ^Surface) {
	if l := layer_of(s); l != nil {
		layer_release_keyboard(s)
		l.surface = nil
		l.mapped = false
		for x, i in comp.layers {
			if x == l {
				ordered_remove(&comp.layers, i)
				break
			}
		}
		layers_arrange()
	}
}

@(private = "file")
layer_shell_impl := wl.Zwlr_Layer_Shell_V1_Requests {
	get_layer_surface = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, surface: ^wl.Resource, output: ^wl.Resource, layer: u32, namespace: cstring) {
		context = base.g_context
		s := surface_from(surface)
		if s.role != .None {
			wl.post_error(resource, u32(wl.Zwlr_Layer_Shell_V1_Error.Role), "surface already has a role")
			return
		}
		res := wl.resource_create(client, &wl.zwlr_layer_surface_v1_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		l := new(Layer_Surface)
		l^ = {resource = res, surface = s, layer = Layer(min(layer, 3)), namespace = strings.clone_from_cstring(namespace)}
		s.role = .Layer
		append(&comp.layers, l)
		wl.resource_set_implementation(res, &layer_surface_impl, l, layer_surface_destroyed)
	},
	destroy = req_destroy,
}

@(private = "file")
bind_layer_shell :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.zwlr_layer_shell_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &layer_shell_impl, nil, nil)
}

layer_init :: proc() {
	wl.global_create(comp.display, &wl.zwlr_layer_shell_v1_interface, 4, nil, bind_layer_shell)
}

layer_shutdown :: proc() {
	delete(comp.layers)
}
