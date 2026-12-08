// xdg-shell (toplevels, popups, positioners), xdg-decoration, and the Window handles
// the engine uses to refer to toplevels.
package wayland

import "core:strings"
import "wc:base"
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
	context = base.g_context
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
	context = base.g_context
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
	context = base.g_context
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
@(private)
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
			toplevel_list_mapped(t.window) // recorders can now pick it (comp_image_copy.odin)
		} else if !has_buffer && t.mapped {
			// Unmapped: the client must redo the initial commit/configure handshake.
			hooks.window_closing(t.window) // keep its last picture for the close animation
			toplevel_list_closed(t.window)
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
		context = base.g_context
		push_window_event(.Request_Move, toplevel_from(resource).window)
	},
	resize           = proc "c" (client: ^wl.Client, resource: ^wl.Resource, seat: ^wl.Resource, serial: u32, edges: u32) {
		context = base.g_context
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
	context = base.g_context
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
	context = base.g_context
	t := toplevel_from(resource)
	hooks.window_closing(t.window) // keeps the last picture for the close animation
	toplevel_list_closed(t.window)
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
	context = base.g_context
	t := toplevel_from(resource)
	delete(t.title)
	t.title = strings.clone_from_cstring(title)
	push_window_event(.Title_Changed, t.window)
	toplevel_list_changed(t.window)
}

@(private = "file")
toplevel_set_app_id :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, app_id: cstring) {
	context = base.g_context
	t := toplevel_from(resource)
	delete(t.app_id)
	t.app_id = strings.clone_from_cstring(app_id)
	toplevel_list_changed(t.window)
}

// A client asks to (un)maximize or (un)fullscreen: the engine decides, then calls
// window_set_state. The spec requires a configure in reply either way.
@(private = "file")
toplevel_request :: proc "contextless" (resource: ^wl.Resource, kind: Window_Event_Kind, on: bool) {
	context = base.g_context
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
	} else if !t.floating && t.size.x > 0 && t.size.y > 0 {
		// (only with a size: "maximized" with 0x0, as in the first configure before the
		// window has a tile, breaks the protocol, and Qt complains)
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
	context = base.g_context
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

