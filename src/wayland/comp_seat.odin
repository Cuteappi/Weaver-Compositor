// wl_seat: pointer and keyboard delivery, focus, implicit and popup grabs, cursors.
//
// The engine works out which window the pointer is over (a ray hits a Screen quad) and
// where on it, in window pixels. Everything after that (which surface in the window's tree,
// enter/leave, serials, grabs) happens here.
package wayland

import "wc:base"

import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "packages:wl"
import "packages:bindings/xkb"

BTN_LEFT   :: 0x110
BTN_RIGHT  :: 0x111
BTN_MIDDLE :: 0x112

Seat :: struct {
	pointers:        [dynamic]^wl.Resource,
	keyboards:       [dynamic]^wl.Resource,

	pointer_focus:   ^Surface,
	pointer_window:  Window,
	press_window:    Window, // the window last clicked in, and when (ns): a client's own
	press_ns:        u64,    // maximize button counts only right after a click (tiling.odin)
	buttons:         [dynamic]u32,
	grab_surface:    ^Surface, // implicit grab: the surface a button was pressed on
	grab_origin:     [2]i32,   // its origin in window pixels when the grab started
	repick:          bool,     // the pointer's target must be found again (a drag ended)

	cursor_surface:  ^Surface,
	cursor_hotspot:  [2]i32,
	cursor_hidden:   bool,     // the focused client asked for no cursor

	keyboard_focus:  ^Surface,
	focused_window:  Window,
	keys:            [dynamic]u32,
	popup_grabs:     [dynamic]^Popup,

	xkb_ctx:         ^xkb.Context,
	keymap:          ^xkb.Keymap,
	xkb_state:       ^xkb.State,
	keymap_fd:       linux.Fd,
	cursor_shape:    u32, // wp_cursor_shape_v1 shape the focused client asked for (0 = none)
	keymap_size:     u32,
	mods:            [4]u32,
}

@(private = "file")
seat_impl := wl.Wl_Seat_Requests {
	get_pointer  = seat_get_pointer,
	get_keyboard = seat_get_keyboard,
	get_touch    = seat_get_touch,
	release      = req_destroy,
}

@(private = "file")
bind_seat :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.wl_seat_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &seat_impl, nil, nil)
	caps := u32(wl.Wl_Seat_Capability.Pointer) | u32(wl.Wl_Seat_Capability.Keyboard)
	wl.wl_seat_send_capabilities(res, caps)
	if version >= wl.WL_SEAT_NAME_SINCE do wl.wl_seat_send_name(res, "seat0")
}

seat_init :: proc() {
	seat := &comp.seat
	seat.xkb_ctx = xkb.context_new(0)
	// NULL rule names make xkbcommon read XKB_DEFAULT_LAYOUT etc. and fall back to "us".
	// Keyboard layout: WC_XKB_LAYOUT / _VARIANT / _OPTIONS / _MODEL (e.g. WC_XKB_LAYOUT=de or
	// "us,ru" with WC_XKB_OPTIONS=grp:alt_shift_toggle). Unset fields fall back to
	// libxkbcommon's XKB_DEFAULT_* variables and then the system default.
	names := xkb.Rule_Names {
		model   = env_cstring("WC_XKB_MODEL"),
		layout  = env_cstring("WC_XKB_LAYOUT"),
		variant = env_cstring("WC_XKB_VARIANT"),
		options = env_cstring("WC_XKB_OPTIONS"),
	}
	seat.keymap = xkb.keymap_new_from_names(seat.xkb_ctx, &names, 0)
	if seat.keymap == nil {
		log.warnf("keyboard layout %q not found; using the default", names.layout)
		seat.keymap = xkb.keymap_new_from_names(seat.xkb_ctx, nil, 0)
	}
	if seat.keymap == nil {
		log.panic("xkbcommon could not compile a keymap")
	}
	seat.xkb_state = xkb.state_new(seat.keymap)

	text := xkb.keymap_get_as_string(seat.keymap, xkb.KEYMAP_FORMAT_TEXT_V1)
	defer free_c_string(rawptr(text))
	n := len(text) + 1 // include the NUL terminator, as clients expect
	fd, err := linux.memfd_create("wc-keymap", {.CLOEXEC, .ALLOW_SEALING})
	if err != .NONE do log.panicf("memfd_create: %v", err)
	linux.write(fd, (cast([^]u8)text)[:n])
	// Seal it so a client cannot modify the keymap other clients read.
	linux.fcntl(fd, linux.F_ADD_SEALS, linux.Seal{.SHRINK, .GROW, .WRITE, .SEAL})
	seat.keymap_fd = fd
	seat.keymap_size = u32(n)

	wl.global_create(comp.display, &wl.wl_seat_interface, 8, nil, bind_seat)
}

seat_shutdown :: proc() {
	seat := &comp.seat
	linux.close(seat.keymap_fd)
	xkb.state_unref(seat.xkb_state)
	xkb.keymap_unref(seat.keymap)
	xkb.context_unref(seat.xkb_ctx)
}

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	@(link_name = "free") free_c_string :: proc(p: rawptr) ---
}

// ---------------------------------------------------------------------------- resources

@(private = "file")
pointer_impl := wl.Wl_Pointer_Requests {
	set_cursor = pointer_set_cursor,
	release    = req_destroy,
}

@(private = "file")
keyboard_impl := wl.Wl_Keyboard_Requests {
	release = req_destroy,
}

@(private = "file")
touch_impl := wl.Wl_Touch_Requests {
	release = req_destroy,
}

@(private = "file")
remove_resource :: proc(list: ^[dynamic]^wl.Resource, res: ^wl.Resource) {
	for r, i in list {
		if r == res { unordered_remove(list, i); return }
	}
}

@(private = "file")
seat_get_pointer :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	context = base.g_context
	res := wl.resource_create(client, &wl.wl_pointer_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &pointer_impl, nil, proc "c" (r: ^wl.Resource) {
		context = base.g_context
		remove_resource(&comp.seat.pointers, r)
	})
	append(&comp.seat.pointers, res)
}

@(private = "file")
seat_get_keyboard :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	context = base.g_context
	seat := &comp.seat
	res := wl.resource_create(client, &wl.wl_keyboard_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &keyboard_impl, nil, proc "c" (r: ^wl.Resource) {
		context = base.g_context
		remove_resource(&comp.seat.keyboards, r)
	})
	append(&seat.keyboards, res)

	wl.wl_keyboard_send_keymap(res, u32(wl.Wl_Keyboard_Keymap_Format.Xkb_V1), i32(seat.keymap_fd), seat.keymap_size)
	if wl.resource_get_version(res) >= wl.WL_KEYBOARD_REPEAT_INFO_SINCE {
		rate, delay := key_repeat()
		wl.wl_keyboard_send_repeat_info(res, rate, delay)
	}
	// A keyboard created while its client already has focus must get an enter too.
	if seat.keyboard_focus != nil && seat.keyboard_focus.client == client {
		keyboard_send_enter(res, seat.keyboard_focus)
	}
}

@(private = "file")
seat_get_touch :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	res := wl.resource_create(client, &wl.wl_touch_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &touch_impl, nil, nil)
}

@(private = "file")
pointer_set_cursor :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32, surface: ^wl.Resource, hotspot_x, hotspot_y: i32) {
	context = base.g_context
	seat := &comp.seat
	if seat.pointer_focus == nil || seat.pointer_focus.client != client do return
	s := surface_from(surface)
	if s != nil {
		if s.role != .None && s.role != .Cursor {
			wl.post_error(resource, u32(wl.Wl_Pointer_Error.Role), "surface already has a role")
			return
		}
		s.role = .Cursor
	}
	seat.cursor_surface = s
	seat.cursor_hotspot = {hotspot_x, hotspot_y}
	seat.cursor_hidden = s == nil
	seat.cursor_shape = 0
}

// ---------------------------------------------------------------------------- lifetime hooks

seat_surface_destroyed :: proc(s: ^Surface) {
	seat := &comp.seat
	if seat.pointer_focus == s do seat.pointer_focus = nil
	if seat.grab_surface == s {
		seat.grab_surface = nil
		clear(&seat.buttons)
	}
	if seat.cursor_surface == s do seat.cursor_surface = nil
	if seat.keyboard_focus == s {
		seat.keyboard_focus = nil
		seat_focus_fallback(s)
	}
	drag_surface_destroyed(s)
}

// A drag took over the pointer: the surface under it gets leave (drag events follow).
seat_drag_started :: proc() {
	pointer_enter(nil, {})
}

// The drag is over: whatever is under the pointer gets it back on the next frame
// (without waiting for the mouse to move, so a click right after a drop lands).
seat_drag_ended :: proc() {
	seat := &comp.seat
	seat.grab_surface = nil
	clear(&seat.buttons)
	seat.repick = true
}

// The surface holding keyboard focus stopped being shown (a menu closed): focus goes to
// the topmost grabbing popup left, else the focused window, else nowhere. `except` is
// the surface going away.
@(private = "file")
seat_focus_fallback :: proc(except: ^Surface) {
	seat := &comp.seat
	#reverse for p in seat.popup_grabs {
		if p.xdg != nil && p.xdg.surface != nil && p.xdg.surface != except {
			keyboard_enter(p.xdg.surface)
			return
		}
	}
	if t := window_toplevel(seat.focused_window); t != nil && t.xdg != nil && t.xdg.surface != nil && t.xdg.surface != except {
		keyboard_enter(t.xdg.surface)
		return
	}
	keyboard_enter(nil)
}

// A toplevel role object is going while its wl_surface may live on: drop focus from it.
seat_toplevel_destroyed :: proc(t: ^Toplevel) {
	seat := &comp.seat
	if kf := seat.keyboard_focus; kf != nil && surface_toplevel(kf) == t do keyboard_enter(nil)
}

seat_window_destroyed :: proc(w: Window) {
	seat := &comp.seat
	if seat.focused_window == w do seat.focused_window = {}
	if seat.pointer_window == w do seat.pointer_window = {}
}

seat_popup_grab :: proc(p: ^Popup) {
	seat := &comp.seat
	for g in seat.popup_grabs do if g == p do return
	append(&seat.popup_grabs, p)
	if p.xdg != nil && p.xdg.surface != nil do keyboard_enter(p.xdg.surface)
}

// Is `p` the top of the grab stack (or is there no grab at all)?
seat_popup_is_topmost :: proc(p: ^Popup) -> bool {
	grabs := comp.seat.popup_grabs[:]
	return len(grabs) == 0 || grabs[len(grabs) - 1] == p
}

seat_popup_destroyed :: proc(p: ^Popup) {
	seat := &comp.seat
	for i := len(seat.popup_grabs) - 1; i >= 0; i -= 1 {
		if seat.popup_grabs[i] == p do ordered_remove(&seat.popup_grabs, i)
	}
	// its wl_surface may live on (to be reused): keys must not keep going to it
	if p.xdg != nil && p.xdg.surface != nil && seat.keyboard_focus == p.xdg.surface {
		if l := p.parent_layer; l != nil && l.surface != nil && l.keyboard != 0 {
			keyboard_enter(l.surface)
		} else {
			seat_focus_fallback(p.xdg.surface)
		}
	}
}

// ---------------------------------------------------------------------------- helpers

// The toplevel a surface ultimately belongs to (through subsurfaces and popups).
surface_toplevel :: proc(s: ^Surface) -> ^Toplevel {
	cur := s
	for depth := 0; cur != nil && depth < 64; depth += 1 {
		switch cur.role {
		case .Toplevel:
			return cur.xdg.toplevel if cur.xdg != nil else nil
		case .Subsurface:
			cur = cur.subsurface.parent if cur.subsurface != nil else nil
		case .Popup:
			if cur.xdg == nil || cur.xdg.popup == nil || cur.xdg.popup.parent == nil do return nil
			cur = cur.xdg.popup.parent.surface
		case .None, .Cursor, .Layer, .Drag_Icon:
			return nil
		}
	}
	return nil
}

@(private = "file")
now_ms :: proc() -> u32 {
	return u32(time_ns() / 1_000_000)
}

@(private = "file")
pointer_enter :: proc(s: ^Surface, local: [2]f64) {
	seat := &comp.seat
	if seat.pointer_focus == s do return
	serial := comp_next_serial()
	if old := seat.pointer_focus; old != nil {
		for p in seat.pointers {
			if wl.resource_get_client(p) != old.client do continue
			wl.wl_pointer_send_leave(p, serial, old.resource)
			if wl.resource_get_version(p) >= wl.WL_POINTER_FRAME_SINCE do wl.wl_pointer_send_frame(p)
		}
	}
	seat.pointer_focus = s
	seat.cursor_shape = 0 // the new surface's client sets its own cursor on enter
	seat.cursor_surface = nil
	seat.cursor_hidden = false
	if s == nil do return
	for p in seat.pointers {
		if wl.resource_get_client(p) != s.client do continue
		wl.wl_pointer_send_enter(p, serial, s.resource, wl.fixed_from_f64(local.x), wl.fixed_from_f64(local.y))
		if wl.resource_get_version(p) >= wl.WL_POINTER_FRAME_SINCE do wl.wl_pointer_send_frame(p)
	}
}

@(private = "file")
keyboard_send_enter :: proc(kb: ^wl.Resource, s: ^Surface) {
	seat := &comp.seat
	keys := wl.array_view(seat.keys[:])
	serial := comp_next_serial()
	wl.wl_keyboard_send_enter(kb, serial, s.resource, &keys)
	wl.wl_keyboard_send_modifiers(kb, serial, seat.mods[0], seat.mods[1], seat.mods[2], seat.mods[3])
}

// Moves keyboard focus to a surface (a window's, or a layer surface's), or to nothing.
keyboard_enter :: proc(s: ^Surface) {
	seat := &comp.seat
	if seat.keyboard_focus == s do return
	if old := seat.keyboard_focus; old != nil {
		serial := comp_next_serial()
		for kb in seat.keyboards {
			if wl.resource_get_client(kb) == old.client do wl.wl_keyboard_send_leave(kb, serial, old.resource)
		}
	}
	old_client := seat.keyboard_focus.client if seat.keyboard_focus != nil else nil
	seat.keyboard_focus = s
	if s == nil do return
	for kb in seat.keyboards {
		if wl.resource_get_client(kb) == s.client do keyboard_send_enter(kb, s)
	}
	data_focus_changed(old_client, s.client) // the focused client gets the selections
}

// ---------------------------------------------------------------------------- engine API

// Gives a window keyboard focus and the "activated" state. Window{} clears focus.
seat_focus_window :: proc(w: Window) {
	seat := &comp.seat
	if seat.focused_window == w && (w == {} || seat.keyboard_focus != nil) do return
	if old := window_toplevel(seat.focused_window); old != nil && old.activated {
		old.activated = false
		toplevel_send_configure(old)
	}
	for len(seat.popup_grabs) > 0 do popup_dismiss_all()
	seat.focused_window = w
	t := window_toplevel(w)
	if t == nil || t.xdg == nil || t.xdg.surface == nil {
		keyboard_enter(nil)
		return
	}
	t.activated = true
	toplevel_send_configure(t)
	keyboard_enter(t.xdg.surface)
}

@(private = "file")
popup_dismiss_all :: proc() {
	seat := &comp.seat
	// Dismiss from the bottom of the stack; popup_dismiss handles children.
	p := seat.popup_grabs[0]
	clear(&seat.popup_grabs)
	popup_dismiss(p)
}

// The window that currently holds an implicit pointer grab (a button is down on it).
// While grabbed, motion keeps going to that window even outside its bounds.
seat_grab_window :: proc() -> (Window, bool) {
	seat := &comp.seat
	// a drag follows the pointer to whatever is under it instead
	if seat.grab_surface == nil || comp.drag != nil do return {}, false
	return seat.pointer_window, true
}

// The topmost surface of window `w` whose visible rect and input region contain `pos`
// (window pixels), and the point in its coordinates.
@(private = "file")
window_surface_at :: proc(w: Window, pos: [2]f64) -> (^Surface, [2]f64) {
	items := make([dynamic]Surface_Item, context.temp_allocator)
	window_items(w, &items)
	#reverse for it in items {
		if pos.x >= f64(it.rect.x) && pos.y >= f64(it.rect.y) &&
		   pos.x < f64(it.rect.x + it.rect.z) && pos.y < f64(it.rect.y + it.rect.w) {
			l := pos - {f64(it.origin.x), f64(it.origin.y)}
			if !surface_accepts_input((^Surface)(it.surface), l) do continue
			return (^Surface)(it.surface), l
		}
	}
	return nil, {}
}

// Pointer moved to `pos` (window pixels) over window `w`. Window{} = over nothing.
seat_pointer_motion :: proc(w: Window, pos: [2]f64) {
	seat := &comp.seat
	time := now_ms()

	if comp.drag != nil {
		seat.pointer_window = w
		target, local := window_surface_at(w, pos)
		drag_motion(target, local, time)
		return
	}
	target: ^Surface
	local: [2]f64
	if seat.grab_surface != nil {
		target = seat.grab_surface
		local = pos - {f64(seat.grab_origin.x), f64(seat.grab_origin.y)}
	} else {
		seat.pointer_window = w
		target, local = window_surface_at(w, pos)
		pointer_enter(target, local)
	}
	if target == nil do return
	for p in seat.pointers {
		if wl.resource_get_client(p) != target.client do continue
		wl.wl_pointer_send_motion(p, time, wl.fixed_from_f64(local.x), wl.fixed_from_f64(local.y))
		if wl.resource_get_version(p) >= wl.WL_POINTER_FRAME_SINCE do wl.wl_pointer_send_frame(p)
	}
}

// The pointer over a layer surface (bar, launcher); `local` is surface-local.
seat_pointer_motion_surface :: proc(s: ^Surface, local: [2]f64) {
	seat := &comp.seat
	if comp.drag != nil {
		seat.pointer_window = {}
		drag_motion(s, local, now_ms())
		return
	}
	if seat.grab_surface != nil && seat.grab_surface != s do return
	seat.pointer_window = {}
	if seat.grab_surface == nil do pointer_enter(s, local)
	time := now_ms()
	for p in seat.pointers {
		if wl.resource_get_client(p) != s.client do continue
		wl.wl_pointer_send_motion(p, time, wl.fixed_from_f64(local.x), wl.fixed_from_f64(local.y))
		if wl.resource_get_version(p) >= wl.WL_POINTER_FRAME_SINCE do wl.wl_pointer_send_frame(p)
	}
}

seat_pointer_button :: proc(button: u32, pressed: bool) {
	seat := &comp.seat
	time := now_ms()
	target := seat.pointer_focus

	if comp.drag != nil {
		// the drag owns the pointer; letting go of the last button drops
		if pressed {
			append(&seat.buttons, button)
		} else {
			for b, i in seat.buttons {
				if b == button { unordered_remove(&seat.buttons, i); break }
			}
			if len(seat.buttons) == 0 do drag_drop()
		}
		return
	}

	if pressed {
		seat.press_window, seat.press_ns = seat.pointer_window, time_ns()
		// A click outside the grabbing popup's client dismisses the popup chain.
		if len(seat.popup_grabs) > 0 {
			grab_client := seat.popup_grabs[0].resource != nil ? wl.resource_get_client(seat.popup_grabs[0].resource) : nil
			if target == nil || target.client != grab_client || target.role != .Popup && surface_toplevel(target) != nil && !surface_in_popup(target) {
				popup_dismiss_all()
			}
		}
		if target == nil do return
		// clicking a layer surface that takes keys on demand gives it the keyboard
		if target.role == .Layer {
			if l := layer_of(target); l != nil && l.keyboard == 2 do keyboard_enter(target)
		}
		if len(seat.buttons) == 0 {
			seat.grab_surface = target
			items := make([dynamic]Surface_Item, context.temp_allocator)
			window_items(seat.pointer_window, &items)
			for it in items {
				if it.surface == target { seat.grab_origin = it.origin; break }
			}
		}
		append(&seat.buttons, button)
	} else {
		found := false
		for b, i in seat.buttons {
			if b == button { unordered_remove(&seat.buttons, i); found = true; break }
		}
		if !found do return // release for a press we never delivered
		target = seat.grab_surface
		if len(seat.buttons) == 0 do seat.grab_surface = nil
		if target == nil do return
	}

	serial := comp_next_serial()
	state := wl.Wl_Pointer_Button_State.Pressed if pressed else .Released
	for p in seat.pointers {
		if wl.resource_get_client(p) != target.client do continue
		wl.wl_pointer_send_button(p, serial, time, button, u32(state))
		if wl.resource_get_version(p) >= wl.WL_POINTER_FRAME_SINCE do wl.wl_pointer_send_frame(p)
	}
}

@(private = "file")
surface_in_popup :: proc(s: ^Surface) -> bool {
	cur := s
	for depth := 0; cur != nil && depth < 64; depth += 1 {
		if cur.role == .Popup do return true
		if cur.role != .Subsurface || cur.subsurface == nil do return false
		cur = cur.subsurface.parent
	}
	return false
}

// Wheel scroll: `steps` in notches (positive = down/right).
seat_pointer_axis :: proc(steps: [2]f32) {
	seat := &comp.seat
	target := seat.pointer_focus
	if target == nil do return
	time := now_ms()
	for p in seat.pointers {
		if wl.resource_get_client(p) != target.client do continue
		version := wl.resource_get_version(p)
		if version >= wl.WL_POINTER_AXIS_SOURCE_SINCE do wl.wl_pointer_send_axis_source(p, u32(wl.Wl_Pointer_Axis_Source.Wheel))
		for i in 0 ..< 2 {
			if steps[i] == 0 do continue
			axis := u32(wl.Wl_Pointer_Axis.Vertical_Scroll) if i == 1 else u32(wl.Wl_Pointer_Axis.Horizontal_Scroll)
			if version >= wl.WL_POINTER_AXIS_VALUE120_SINCE {
				wl.wl_pointer_send_axis_value120(p, axis, i32(steps[i] * 120))
			} else if version >= wl.WL_POINTER_AXIS_DISCRETE_SINCE {
				wl.wl_pointer_send_axis_discrete(p, axis, i32(steps[i]))
			}
			wl.wl_pointer_send_axis(p, time, axis, wl.fixed_from_f64(f64(steps[i]) * 15))
		}
		if version >= wl.WL_POINTER_FRAME_SINCE do wl.wl_pointer_send_frame(p)
	}
}

// A key changed state. `key` is a Linux evdev keycode (KEY_*), not an xkb keycode.
seat_keyboard_key :: proc(key: u32, pressed: bool) {
	seat := &comp.seat
	if pressed {
		for k in seat.keys do if k == key do return // already down (host auto-repeat)
		append(&seat.keys, key)
	} else {
		found := false
		for k, i in seat.keys {
			if k == key { unordered_remove(&seat.keys, i); found = true; break }
		}
		if !found do return
	}

	xkb.state_update_key(seat.xkb_state, key + 8, .Down if pressed else .Up)
	mods := [4]u32 {
		xkb.state_serialize_mods(seat.xkb_state, xkb.STATE_MODS_DEPRESSED),
		xkb.state_serialize_mods(seat.xkb_state, xkb.STATE_MODS_LATCHED),
		xkb.state_serialize_mods(seat.xkb_state, xkb.STATE_MODS_LOCKED),
		xkb.state_serialize_layout(seat.xkb_state, xkb.STATE_LAYOUT_EFFECTIVE),
	}

	target := seat.keyboard_focus
	if target == nil {
		seat.mods = mods
		return
	}
	time := now_ms()
	serial := comp_next_serial()
	state := wl.Wl_Keyboard_Key_State.Pressed if pressed else .Released
	for kb in seat.keyboards {
		if wl.resource_get_client(kb) != target.client do continue
		wl.wl_keyboard_send_key(kb, serial, time, key, u32(state))
		if mods != seat.mods {
			wl.wl_keyboard_send_modifiers(kb, serial, mods[0], mods[1], mods[2], mods[3])
		}
	}
	seat.mods = mods
}

// The host window lost focus: release everything so no key or button stays stuck.
seat_release_all :: proc() {
	seat := &comp.seat
	for len(seat.keys) > 0 do seat_keyboard_key(seat.keys[len(seat.keys) - 1], false)
	for len(seat.buttons) > 0 do seat_pointer_button(seat.buttons[len(seat.buttons) - 1], false)
}

seat_pointer_clear :: proc() {
	if len(comp.seat.buttons) == 0 do pointer_enter(nil, {})
}

@(private = "file")
env_cstring :: proc(name: string) -> cstring {
	v := os.get_env(name, context.temp_allocator)
	return strings.clone_to_cstring(v, context.temp_allocator) if v != "" else nil
}

// Key repeat: a held key starts repeating after `delay` ms, `rate` times a second. Apps
// repeat keys themselves with these numbers (wl_keyboard.repeat_info); on a VT WC repeats
// its own keys (the drawer launcher) with them too. The defaults are the user's Hyprland
// settings (repeat_delay 250, repeat_rate 35); WC_REPEAT_DELAY / WC_REPEAT_RATE change them.
key_repeat :: proc() -> (rate, delay: i32) {
	@(static) cached: [2]i32
	if cached == {} {
		cached = {35, 250}
		if v, ok := strconv.parse_int(os.get_env("WC_REPEAT_RATE", context.temp_allocator)); ok do cached[0] = i32(clamp(v, 0, 1000))
		if v, ok := strconv.parse_int(os.get_env("WC_REPEAT_DELAY", context.temp_allocator)); ok do cached[1] = i32(clamp(v, 1, 5000))
	}
	return cached[0], cached[1]
}
