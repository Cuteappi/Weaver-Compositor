// xdg_positioner: where a popup goes relative to its parent, and sliding, flipping or
// resizing it to stay on the output.
package wayland

import "wc:base"
import "packages:wl"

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

@(private)
positioner_from :: proc "contextless" (resource: ^wl.Resource) -> ^Positioner {
	return cast(^Positioner)wl.resource_get_user_data(resource)
}

@(private = "file")
positioner_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	free(positioner_from(resource))
}

@(private)
wm_base_create_positioner :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	context = base.g_context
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
		r := hooks.desktop_rect(x.toplevel.window) or_return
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
@(private)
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
			if ds, ok := hooks.desktop_size(top.window); ok do out = {i32(ds.x), i32(ds.y)}
		}
		p.position, p.size = positioner_unconstrain(p.positioner, {-origin.x, -origin.y, out.x, out.y})
	} else {
		p.position, p.size = positioner_place(p.positioner), p.positioner.size
	}
}
