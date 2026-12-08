// xdg-shell (toplevels, popups, positioners), xdg-decoration, and the Window handles
// the engine uses to refer to toplevels.
package wc

import "core:strings"
import "packages:wl"

Xdg_Surface :: struct {
	resource:          ^wl.Resource,
	surface:           ^Surface,
	toplevel:          ^Toplevel,
	popup:             ^Popup,
	popups:            [dynamic]^Popup, // popups whose parent is this surface
	geometry:          [4]i32,          // x, y, w, h in surface coordinates
	has_geometry:      bool, // set by a commit (comp_state.odin)
	configure_serial:  u32,
	sent_serials:      [dynamic]u32, // configures not acked yet, oldest first
	configured:        bool, // client acked at least one configure
	initial_commit:    bool, // the first (buffer-less) commit has happened
}

Toplevel :: struct {
	resource:       ^wl.Resource,
	xdg:            ^Xdg_Surface,
	window:         Window,
	title:          string,
	app_id:         string,
	size:           [2]i32, // last configured size (0 = client decides)
	activated:      bool,
	mapped:         bool,
	decoration:     ^wl.Resource,
	// state decided by the engine (window_set_state), reflected in configure events
	fullscreen:     bool,
	maximized:      bool,
	floating:       bool,
	// what the client asked for
	want_fullscreen: bool,
	want_maximized:  bool,
	resize_edges:    u32,
	min_size, max_size: [2]i32,
	parent:          Window,
}

Positioner :: struct {
	size:        [2]i32,
	anchor_rect: [4]i32,
	anchor:      u32,
	gravity:     u32,
	offset:      [2]i32,
	adjustment:  u32, // Xdg_Positioner_Constraint_Adjustment bits
	has_size, has_anchor_rect: bool,
}

Popup :: struct {
	resource:     ^wl.Resource,
	xdg:          ^Xdg_Surface,
	parent:       ^Xdg_Surface,
	parent_layer: ^Layer_Surface, // instead of `parent`: a layer surface's popup (bar menus)
	positioner:   Positioner,
	position:     [2]i32, // popup geometry origin relative to the parent's geometry origin
	size:         [2]i32, // configured size (the positioner's, unless resized to fit)
	grabbed:      bool,
}

// ---------------------------------------------------------------------------- xdg_wm_base

@(private = "file")
wm_base_impl := wl.Xdg_Wm_Base_Requests {
	destroy           = req_destroy,
	create_positioner = wm_base_create_positioner,
	get_xdg_surface   = wm_base_get_xdg_surface,
	pong              = proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32) {},
}

@(private = "file")
bind_wm_base :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.xdg_wm_base_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &wm_base_impl, nil, nil)
}

xdg_init :: proc() {
	wl.global_create(comp.display, &wl.xdg_wm_base_interface, 6, nil, bind_wm_base)
	wl.global_create(comp.display, &wl.zxdg_decoration_manager_v1_interface, 1, nil, bind_decoration_manager)
}

// ---------------------------------------------------------------------------- positioner

@(private = "file")
positioner_impl := wl.Xdg_Positioner_Requests {
	destroy = req_destroy,
	set_size = proc "c" (client: ^wl.Client, resource: ^wl.Resource, width, height: i32) {
		if width <= 0 || height <= 0 {
			wl.post_error(resource, u32(wl.Xdg_Positioner_Error.Invalid_Input), "invalid positioner size")
			return
		}
		pos := positioner_from(resource)
		pos.size, pos.has_size = {width, height}, true
	},
	set_anchor_rect = proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y, width, height: i32) {
		if width < 0 || height < 0 {
			wl.post_error(resource, u32(wl.Xdg_Positioner_Error.Invalid_Input), "invalid anchor rect")
			return
		}
		pos := positioner_from(resource)
		pos.anchor_rect, pos.has_anchor_rect = {x, y, width, height}, true
	},
	set_anchor = proc "c" (client: ^wl.Client, resource: ^wl.Resource, anchor: u32) {
		positioner_from(resource).anchor = anchor
	},
	set_gravity = proc "c" (client: ^wl.Client, resource: ^wl.Resource, gravity: u32) {
		positioner_from(resource).gravity = gravity
	},
	set_constraint_adjustment = proc "c" (client: ^wl.Client, resource: ^wl.Resource, constraint_adjustment: u32) {
		positioner_from(resource).adjustment = constraint_adjustment
	},
	set_offset = proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y: i32) {
		positioner_from(resource).offset = {x, y}
	},
	set_reactive = proc "c" (client: ^wl.Client, resource: ^wl.Resource) {},
	set_parent_size = proc "c" (client: ^wl.Client, resource: ^wl.Resource, parent_width, parent_height: i32) {},
	set_parent_configure = proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32) {},
}

@(private = "file")
positioner_from :: proc "contextless" (resource: ^wl.Resource) -> ^Positioner {
	return cast(^Positioner)wl.resource_get_user_data(resource)
}

@(private = "file")
positioner_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = g_context
	free(positioner_from(resource))
}

@(private = "file")
wm_base_create_positioner :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	context = g_context
	res := wl.resource_create(client, &wl.xdg_positioner_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &positioner_impl, new(Positioner), positioner_destroyed)
}

// Where a popup's geometry goes, relative to its parent's geometry, before any constraint.
positioner_place :: proc(p: Positioner) -> [2]i32 {
	ar := p.anchor_rect
	ax, ay := ar.x + ar.z / 2, ar.y + ar.w / 2
	A :: wl.Xdg_Positioner_Anchor
	switch A(p.anchor) {
	case .Top:          ay = ar.y
	case .Bottom:       ay = ar.y + ar.w
	case .Left:         ax = ar.x
	case .Right:        ax = ar.x + ar.z
	case .Top_Left:     ax, ay = ar.x, ar.y
	case .Bottom_Left:  ax, ay = ar.x, ar.y + ar.w
	case .Top_Right:    ax, ay = ar.x + ar.z, ar.y
	case .Bottom_Right: ax, ay = ar.x + ar.z, ar.y + ar.w
	case .None:
	}
	x, y := ax - p.size.x / 2, ay - p.size.y / 2
	G :: wl.Xdg_Positioner_Gravity
	switch G(p.gravity) {
	case .Top:          y = ay - p.size.y
	case .Bottom:       y = ay
	case .Left:         x = ax - p.size.x
	case .Right:        x = ax
	case .Top_Left:     x, y = ax - p.size.x, ay - p.size.y
	case .Bottom_Left:  x, y = ax - p.size.x, ay
	case .Top_Right:    x, y = ax, ay - p.size.y
	case .Bottom_Right: x, y = ax, ay
	case .None:
	}
	return {x + p.offset.x, y + p.offset.y}
}

// Keeps a popup inside `c` (the output, relative to the parent's geometry origin) as the
// client allows, per axis: flip anchor and gravity to the other side if that fits, else
// slide it in, else shrink it to the part that fits. Returns position and size.
positioner_unconstrain :: proc(p: Positioner, c: [4]i32) -> (pos, size: [2]i32) {
	CA :: wl.Xdg_Positioner_Constraint_Adjustment
	pos, size = positioner_place(p), p.size
	fits :: proc(pos, size: [2]i32, c: [4]i32, axis: int) -> bool {
		return pos[axis] >= c[axis] && pos[axis] + size[axis] <= c[axis] + c[axis + 2]
	}
	// anchor and gravity mirrored on one axis (left <-> right or top <-> bottom)
	flip :: proc(v: u32, axis: int) -> u32 {
		// edge values: anchor and gravity share them (1 top, 2 bottom, 3 left, 4 right,
		// 5 top-left, 6 bottom-left, 7 top-right, 8 bottom-right)
		if axis == 0 {
			switch v {
			case 3: return 4
			case 4: return 3
			case 5: return 7
			case 7: return 5
			case 6: return 8
			case 8: return 6
			}
		} else {
			switch v {
			case 1: return 2
			case 2: return 1
			case 5: return 6
			case 6: return 5
			case 7: return 8
			case 8: return 7
			}
		}
		return v
	}
	FLIP   := [2]CA{.Flip_X, .Flip_Y}
	SLIDE  := [2]CA{.Slide_X, .Slide_Y}
	RESIZE := [2]CA{.Resize_X, .Resize_Y}
	for axis in 0 ..< 2 {
		if fits(pos, size, c, axis) do continue
		if p.adjustment & u32(FLIP[axis]) != 0 {
			q := p
			q.anchor, q.gravity = flip(p.anchor, axis), flip(p.gravity, axis)
			if axis == 0 do q.offset.x = -p.offset.x
			else do q.offset.y = -p.offset.y
			fp := positioner_place(q)
			if fits(fp, size, c, axis) {
				pos[axis] = fp[axis]
				continue
			}
		}
		if p.adjustment & u32(SLIDE[axis]) != 0 {
			// overflowing the far edge moves it back; the near edge wins if both overflow
			if pos[axis] + size[axis] > c[axis] + c[axis + 2] do pos[axis] = c[axis] + c[axis + 2] - size[axis]
			if pos[axis] < c[axis] do pos[axis] = c[axis]
			if fits(pos, size, c, axis) do continue
		}
		if p.adjustment & u32(RESIZE[axis]) != 0 {
			lo := max(pos[axis], c[axis])
			hi := min(pos[axis] + size[axis], c[axis] + c[axis + 2])
			if hi > lo {
				pos[axis], size[axis] = lo, hi - lo
			}
		}
	}
	return
}

// The absolute position (output pixels) of an xdg surface's geometry origin, if known.
@(private = "file")
xdg_origin :: proc(x: ^Xdg_Surface, depth := 0) -> (o: [2]i32, ok: bool) {
	if x == nil || depth > 32 do return
	if x.toplevel != nil {
		r := window_desktop_rect(x.toplevel.window) or_return
		return {i32(r[0]), i32(r[1])}, true
	}
	if p := x.popup; p != nil {
		if p.parent != nil {
			po := xdg_origin(p.parent, depth + 1) or_return
			return po + p.position, true
		}
		if p.parent_layer != nil do return p.parent_layer.pos + p.position, true
	}
	return
}

// The toplevel a popup (or a chain of popups) belongs to, if any.
@(private = "file")
popup_toplevel :: proc(p: ^Popup) -> ^Toplevel {
	x := p.parent
	for depth := 0; x != nil && depth < 32; depth += 1 {
		if x.toplevel != nil do return x.toplevel
		if x.popup == nil do return nil
		x = x.popup.parent
	}
	return nil
}

// Places a popup from its positioner, kept on its desktop.
@(private = "file")
popup_place :: proc(p: ^Popup) {
	origin, known := [2]i32{}, false
	if p.parent != nil {
		origin, known = xdg_origin(p.parent)
	} else if p.parent_layer != nil {
		origin, known = p.parent_layer.pos, true
	}
	if known {
		// kept on the window's desktop (a CRT desktop is smaller than the output), or on
		// the output for a layer surface's popups
		out := comp.output_size
		if top := popup_toplevel(p); top != nil {
			if ds, ok := window_desktop_size(top.window); ok do out = {i32(ds.x), i32(ds.y)}
		}
		p.position, p.size = positioner_unconstrain(p.positioner, {-origin.x, -origin.y, out.x, out.y})
	} else {
		p.position, p.size = positioner_place(p.positioner), p.positioner.size
	}
}

// ---------------------------------------------------------------------------- xdg_surface

@(private = "file")
xdg_surface_impl := wl.Xdg_Surface_Requests {
	destroy             = req_destroy,
	get_toplevel        = xdg_surface_get_toplevel,
	get_popup           = xdg_surface_get_popup,
	set_window_geometry = xdg_surface_set_window_geometry,
	ack_configure       = xdg_surface_ack_configure,
}

xdg_from :: proc "contextless" (resource: ^wl.Resource) -> ^Xdg_Surface {
	if resource == nil do return nil
	return cast(^Xdg_Surface)wl.resource_get_user_data(resource)
}

@(private = "file")
wm_base_get_xdg_surface :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, surface: ^wl.Resource) {
	context = g_context
	s := surface_from(surface)
	if s.role != .None && s.role != .Toplevel && s.role != .Popup {
		wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Role), "surface already has another role")
		return
	}
	if s.xdg != nil || s.has_buffer {
		wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Invalid_Surface_State), "surface already has a buffer or xdg_surface")
		return
	}
	res := wl.resource_create(client, &wl.xdg_surface_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	x := new(Xdg_Surface)
	x.resource = res
	x.surface = s
	s.xdg = x
	wl.resource_set_implementation(res, &xdg_surface_impl, x, xdg_surface_destroyed)
}

@(private = "file")
xdg_surface_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = g_context
	x := xdg_from(resource)
	if (x.toplevel != nil || x.popup != nil) && !wl.client_is_dying(wl.resource_get_client(resource)) {
		wl.post_error(resource, u32(wl.Xdg_Surface_Error.Defunct_Role_Object), "xdg_surface destroyed before its role object")
	}
	if x.surface != nil do x.surface.xdg = nil
	if x.toplevel != nil do x.toplevel.xdg = nil
	if x.popup != nil do x.popup.xdg = nil
	for p in x.popups do p.parent = nil
	delete(x.popups)
	delete(x.sent_serials)
	free(x)
}

@(private = "file")
xdg_surface_set_window_geometry :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y, width, height: i32) {
	if width <= 0 || height <= 0 {
		wl.post_error(resource, u32(wl.Xdg_Surface_Error.Invalid_Size), "window geometry must be positive")
		return
	}
	xs := xdg_from(resource)
	if xs.surface == nil do return
	xs.surface.pending.geometry = {x, y, width, height}
	xs.surface.pending.geometry_set = true
}

@(private = "file")
xdg_surface_ack_configure :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32) {
	context = g_context
	x := xdg_from(resource)
	if x.toplevel == nil && x.popup == nil {
		wl.post_error(resource, u32(wl.Xdg_Surface_Error.Not_Constructed), "ack_configure on an xdg_surface without a role")
		return
	}
	// The serial must be one we sent and have not seen acked; acking it also acks the
	// older ones.
	for sent, i in x.sent_serials {
		if sent == serial {
			remove_range(&x.sent_serials, 0, i + 1)
			x.configured = true
			return
		}
	}
	wl.post_error(resource, u32(wl.Xdg_Surface_Error.Invalid_Serial), "ack_configure with a serial that was never sent")
}

xdg_surface_send_configure :: proc(x: ^Xdg_Surface) {
	x.configure_serial = comp_next_serial()
	if len(x.sent_serials) >= 256 do ordered_remove(&x.sent_serials, 0) // a client that never acks
	append(&x.sent_serials, x.configure_serial)
	wl.xdg_surface_send_configure(x.resource, x.configure_serial)
}

// The role object went away: the xdg_surface may get a new role, starting over.
@(private = "file")
xdg_surface_reset :: proc(x: ^Xdg_Surface) {
	x.initial_commit, x.configured, x.has_geometry = false, false, false
	clear(&x.sent_serials)
}

// Called when a committed state is applied, after the generic state (geometry included).
xdg_surface_commit :: proc(x: ^Xdg_Surface) {
	if !x.has_geometry && x.surface != nil {
		x.geometry = {0, 0, x.surface.size.x, x.surface.size.y}
	}

	if x.toplevel != nil {
		t := x.toplevel
		if !x.initial_commit {
			x.initial_commit = true
			push_window_event(.Created, t.window) // the engine answers with window_configure
			return
		}
		has_buffer := x.surface != nil && x.surface.has_buffer
		if has_buffer && !t.mapped && x.configured {
			t.mapped = true
			push_window_event(.Mapped, t.window)
		} else if !has_buffer && t.mapped {
			// Unmapped: the client must redo the initial commit/configure handshake.
			scene_window_closing(t.window) // keep its last picture for the close animation
			t.mapped = false
			x.initial_commit = false
			x.configured = false
			push_window_event(.Unmapped, t.window)
		}
	} else if x.popup != nil {
		if !x.initial_commit {
			x.initial_commit = true
			popup_send_configure(x.popup)
		}
	}
}

// ---------------------------------------------------------------------------- toplevel

@(private = "file")
toplevel_impl := wl.Xdg_Toplevel_Requests {
	destroy          = req_destroy,
	set_parent       = proc "c" (client: ^wl.Client, resource: ^wl.Resource, parent: ^wl.Resource) {
		t := toplevel_from(resource)
		p := toplevel_from(parent) if parent != nil else nil
		t.parent = p.window if p != nil else {}
	},
	set_title        = toplevel_set_title,
	set_app_id       = toplevel_set_app_id,
	show_window_menu = proc "c" (client: ^wl.Client, resource: ^wl.Resource, seat: ^wl.Resource, serial: u32, x, y: i32) {},
	move             = proc "c" (client: ^wl.Client, resource: ^wl.Resource, seat: ^wl.Resource, serial: u32) {
		context = g_context
		push_window_event(.Request_Move, toplevel_from(resource).window)
	},
	resize           = proc "c" (client: ^wl.Client, resource: ^wl.Resource, seat: ^wl.Resource, serial: u32, edges: u32) {
		context = g_context
		t := toplevel_from(resource)
		t.resize_edges = edges
		push_window_event(.Request_Resize, t.window)
	},
	set_max_size     = proc "c" (client: ^wl.Client, resource: ^wl.Resource, width, height: i32) {
		toplevel_from(resource).max_size = {max(width, 0), max(height, 0)}
	},
	set_min_size     = proc "c" (client: ^wl.Client, resource: ^wl.Resource, width, height: i32) {
		toplevel_from(resource).min_size = {max(width, 0), max(height, 0)}
	},
	set_maximized    = proc "c" (client: ^wl.Client, resource: ^wl.Resource) { toplevel_request(resource, .Request_Maximize, true) },
	unset_maximized  = proc "c" (client: ^wl.Client, resource: ^wl.Resource) { toplevel_request(resource, .Request_Maximize, false) },
	set_fullscreen   = proc "c" (client: ^wl.Client, resource: ^wl.Resource, output: ^wl.Resource) { toplevel_request(resource, .Request_Fullscreen, true) },
	unset_fullscreen = proc "c" (client: ^wl.Client, resource: ^wl.Resource) { toplevel_request(resource, .Request_Fullscreen, false) },
	set_minimized    = proc "c" (client: ^wl.Client, resource: ^wl.Resource) {},
}

toplevel_from :: proc "contextless" (resource: ^wl.Resource) -> ^Toplevel {
	return cast(^Toplevel)wl.resource_get_user_data(resource)
}

@(private = "file")
xdg_surface_get_toplevel :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	context = g_context
	x := xdg_from(resource)
	if x.surface == nil || x.toplevel != nil || x.popup != nil || x.surface.role != .None && x.surface.role != .Toplevel {
		wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Role), "surface already has a role")
		return
	}
	res := wl.resource_create(client, &wl.xdg_toplevel_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	t := new(Toplevel)
	t.resource = res
	t.xdg = x
	x.toplevel = t
	x.surface.role = .Toplevel
	t.window = window_alloc(t)
	wl.resource_set_implementation(res, &toplevel_impl, t, toplevel_destroyed)
}

@(private = "file")
toplevel_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = g_context
	t := toplevel_from(resource)
	scene_window_closing(t.window) // keeps the last picture for the close animation
	seat_toplevel_destroyed(t) // focus may sit on its surface, which can outlive the role
	if t.xdg != nil {
		t.xdg.toplevel = nil
		xdg_surface_reset(t.xdg)
	}
	seat_window_destroyed(t.window)
	push_window_event(.Destroyed, t.window)
	window_free(t.window)
	delete(t.title)
	delete(t.app_id)
	if t.decoration != nil do wl.resource_set_user_data(t.decoration, nil)
	free(t)
}

@(private = "file")
toplevel_set_title :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, title: cstring) {
	context = g_context
	t := toplevel_from(resource)
	delete(t.title)
	t.title = strings.clone_from_cstring(title)
	push_window_event(.Title_Changed, t.window)
}

@(private = "file")
toplevel_set_app_id :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, app_id: cstring) {
	context = g_context
	t := toplevel_from(resource)
	delete(t.app_id)
	t.app_id = strings.clone_from_cstring(app_id)
}

// A client asks to (un)maximize or (un)fullscreen: the engine decides, then calls
// window_set_state. The spec requires a configure in reply either way.
@(private = "file")
toplevel_request :: proc "contextless" (resource: ^wl.Resource, kind: Window_Event_Kind, on: bool) {
	context = g_context
	t := toplevel_from(resource)
	if kind == .Request_Fullscreen do t.want_fullscreen = on
	else do t.want_maximized = on
	push_window_event(kind, t.window)
	if t.xdg != nil && t.xdg.initial_commit do toplevel_send_configure(t)
}

toplevel_send_configure :: proc(t: ^Toplevel) {
	if t.xdg == nil do return
	S :: wl.Xdg_Toplevel_State
	states := make([dynamic]u32, context.temp_allocator)
	// Tiled windows: "maximized" + "tiled" make clients use exactly the size we send and
	// drop their shadows and rounded corners. Floating windows get neither; fullscreen
	// windows get "fullscreen".
	if t.fullscreen {
		append(&states, u32(S.Fullscreen))
	} else if !t.floating {
		append(&states, u32(S.Maximized))
		if wl.resource_get_version(t.resource) >= wl.XDG_TOPLEVEL_CONFIGURE_BOUNDS_SINCE {
			append(&states, u32(S.Tiled_Left), u32(S.Tiled_Right), u32(S.Tiled_Top), u32(S.Tiled_Bottom))
		}
	}
	if t.activated do append(&states, u32(S.Activated))
	arr := wl.array_view(states[:])
	wl.xdg_toplevel_send_configure(t.resource, t.size.x, t.size.y, &arr)
	xdg_surface_send_configure(t.xdg)
}

// ---------------------------------------------------------------------------- popups

@(private = "file")
popup_impl := wl.Xdg_Popup_Requests {
	destroy    = req_destroy,
	grab       = popup_grab,
	reposition = popup_reposition,
}

@(private = "file")
xdg_surface_get_popup :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, parent: ^wl.Resource, positioner: ^wl.Resource) {
	context = g_context
	x := xdg_from(resource)
	if x.surface == nil || x.toplevel != nil || x.popup != nil || x.surface.role != .None && x.surface.role != .Popup {
		wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Role), "surface already has a role")
		return
	}
	pos := positioner_from(positioner)
	if !pos.has_size || !pos.has_anchor_rect {
		wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Invalid_Positioner), "positioner has no size or anchor rect")
		return
	}
	par := xdg_from(parent) // nil: the parent comes from another protocol (layer shell)
	for cur, depth := par, 0; cur != nil; depth += 1 {
		if cur == x || depth > 64 {
			wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Invalid_Popup_Parent), "a popup cannot be its own ancestor")
			return
		}
		cur = cur.popup.parent if cur.popup != nil else nil
	}
	res := wl.resource_create(client, &wl.xdg_popup_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	p := new(Popup)
	p.resource = res
	p.xdg = x
	p.parent = par
	p.positioner = pos^
	popup_place(p)
	x.popup = p
	x.surface.role = .Popup
	if p.parent != nil do append(&p.parent.popups, p)
	wl.resource_set_implementation(res, &popup_impl, p, popup_destroyed)
}

popup_from :: proc "contextless" (resource: ^wl.Resource) -> ^Popup {
	return cast(^Popup)wl.resource_get_user_data(resource)
}

@(private = "file")
popup_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = g_context
	p := popup_from(resource)
	if p.grabbed && !seat_popup_is_topmost(p) && !wl.client_is_dying(wl.resource_get_client(resource)) {
		wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Not_The_Topmost_Popup), "a grabbing popup must be destroyed after the popups above it")
	}
	seat_popup_destroyed(p) // moves keyboard focus back if the popup had it
	if p.xdg != nil {
		p.xdg.popup = nil
		xdg_surface_reset(p.xdg)
	}
	if p.parent != nil {
		for c, i in p.parent.popups {
			if c == p { ordered_remove(&p.parent.popups, i); break }
		}
	}
	if l := p.parent_layer; l != nil {
		for c, i in l.popups {
			if c == p { ordered_remove(&l.popups, i); break }
		}
	}
	free(p)
}

popup_send_configure :: proc(p: ^Popup) {
	if p.xdg == nil do return
	wl.xdg_popup_send_configure(p.resource, p.position.x, p.position.y, p.size.x, p.size.y)
	xdg_surface_send_configure(p.xdg)
}

@(private = "file")
popup_grab :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, seat: ^wl.Resource, serial: u32) {
	context = g_context
	p := popup_from(resource)
	if p.grabbed do return
	if p.xdg != nil && p.xdg.surface != nil && p.xdg.surface.has_buffer {
		wl.post_error(resource, u32(wl.Xdg_Popup_Error.Invalid_Grab), "grab on a popup that is already mapped")
		return
	}
	// Nested grabbing popups must sit on the topmost grabbing popup; otherwise the grab
	// is denied, which means the popup is dismissed.
	if par := p.parent; par != nil && par.popup != nil && !seat_popup_is_topmost(par.popup) {
		wl.xdg_popup_send_popup_done(p.resource)
		return
	}
	p.grabbed = true
	seat_popup_grab(p)
}

// A layer surface's popup (zwlr_layer_surface_v1.get_popup): created without a parent.
layer_popup_attach :: proc(l: ^Layer_Surface, popup_res: ^wl.Resource) {
	p := popup_from(popup_res)
	if p.parent != nil || p.parent_layer != nil {
		wl.post_error(popup_res, u32(wl.Xdg_Wm_Base_Error.Invalid_Popup_Parent), "popup already has a parent")
		return
	}
	p.parent_layer = l
	append(&l.popups, p)
	popup_place(p)
}

@(private = "file")
popup_reposition :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, positioner: ^wl.Resource, token: u32) {
	context = g_context
	p := popup_from(resource)
	pos := positioner_from(positioner)
	if !pos.has_size || !pos.has_anchor_rect {
		wl.post_error(resource, u32(wl.Xdg_Wm_Base_Error.Invalid_Positioner), "positioner has no size or anchor rect")
		return
	}
	p.positioner = pos^
	popup_place(p)
	wl.xdg_popup_send_repositioned(p.resource, token)
	popup_send_configure(p)
}

// Dismisses a popup and every popup stacked on it.
popup_dismiss :: proc(p: ^Popup, depth := 0) {
	if p.xdg != nil && depth < 64 {
		for i := len(p.xdg.popups) - 1; i >= 0; i -= 1 do popup_dismiss(p.xdg.popups[i], depth + 1)
	}
	wl.xdg_popup_send_popup_done(p.resource)
	p.grabbed = false
}

// ---------------------------------------------------------------------------- decorations

// We always answer "server side" and draw no decorations: the 3D object a window sits
// on (a TV, a monitor model) is its frame.

@(private = "file")
decoration_manager_impl := wl.Zxdg_Decoration_Manager_V1_Requests {
	destroy                  = req_destroy,
	get_toplevel_decoration  = decoration_manager_get,
}

@(private = "file")
decoration_impl := wl.Zxdg_Toplevel_Decoration_V1_Requests {
	destroy    = req_destroy,
	set_mode   = proc "c" (client: ^wl.Client, resource: ^wl.Resource, mode: u32) { decoration_send(resource) },
	unset_mode = proc "c" (client: ^wl.Client, resource: ^wl.Resource) { decoration_send(resource) },
}

@(private = "file")
decoration_send :: proc "contextless" (resource: ^wl.Resource) {
	context = g_context
	t := cast(^Toplevel)wl.resource_get_user_data(resource)
	wl.zxdg_toplevel_decoration_v1_send_configure(resource, u32(wl.Zxdg_Toplevel_Decoration_V1_Mode.Server_Side))
	if t != nil && t.xdg != nil && t.xdg.initial_commit do xdg_surface_send_configure(t.xdg)
}

@(private = "file")
decoration_destroyed :: proc "c" (resource: ^wl.Resource) {
	t := cast(^Toplevel)wl.resource_get_user_data(resource)
	if t != nil do t.decoration = nil
}

@(private = "file")
decoration_manager_get :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, toplevel: ^wl.Resource) {
	t := toplevel_from(toplevel)
	if t.decoration != nil {
		wl.post_error(resource, u32(wl.Zxdg_Toplevel_Decoration_V1_Error.Already_Constructed), "toplevel already has a decoration object")
		return
	}
	res := wl.resource_create(client, &wl.zxdg_toplevel_decoration_v1_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &decoration_impl, t, decoration_destroyed)
	t.decoration = res
	decoration_send(res)
}

@(private = "file")
bind_decoration_manager :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.zxdg_decoration_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &decoration_manager_impl, nil, nil)
}

// ---------------------------------------------------------------------------- windows (engine API)

@(private = "file")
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

@(private = "file")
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

// One drawable piece of a window. Coordinates are in "window pixels": the origin is
// the toplevel's window-geometry origin.
Surface_Item :: struct {
	surface: ^Surface,     // compositor-internal; used for hit testing
	origin:  [2]i32,       // surface origin in window pixels (unclipped)
	rect:    [4]f32,       // visible rect after clipping: x, y, w, h
	uv:      [4]f32,       // texture offset.xy, scale.zw
	texture: Texture_Handle,
	layer:   int,          // 0 = window, 1+ = popup depth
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
