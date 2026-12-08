// xdg_popup: menus and tooltips, their grabs, and dismissing them.
package wayland

import "wc:base"
import "packages:wl"

// ---------------------------------------------------------------------------- popups

@(private = "file")
popup_impl := wl.Xdg_Popup_Requests {
	destroy    = req_destroy,
	grab       = popup_grab,
	reposition = popup_reposition,
}

@(private)
xdg_surface_get_popup :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, parent: ^wl.Resource, positioner: ^wl.Resource) {
	context = base.g_context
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
	context = base.g_context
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
	context = base.g_context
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
	context = base.g_context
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
