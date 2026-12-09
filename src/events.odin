// Input events (SDL's, or libinput's translated to them): keys, pointer, buttons, wheel;
// what is under the pointer; and which cursor to show.
package wc

import "wc:base"
import sdl "vendor:sdl3"

// Keyboard and mouse events (skipped with --scripted-input, so a real pointer resting over
// the window cannot disturb a scripted test).
is_input_event :: proc(t: sdl.EventType) -> bool {
	#partial switch t {
	case .KEY_DOWN, .KEY_UP, .TEXT_INPUT, .MOUSE_MOTION, .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP, .MOUSE_WHEEL:
		return true
	}
	return false
}

handle_event :: proc(ev: ^sdl.Event) {
	#partial switch ev.type {
	case .QUIT, .WINDOW_CLOSE_REQUESTED:
		input.quit = true

	case .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_RESIZED:
		r.swapchain_dirty = true
		w, h: i32
		sdl.GetWindowSizeInPixels(r.window, &w, &h)
		if w > 0 && h > 0 do scene_set_output(w, h)

	case .WINDOW_FOCUS_LOST:
		seat_release_all()
		input.orbit_drag = false
		input.consumed = {}

	case .KEY_DOWN, .KEY_UP:
		k := ev.key
		// screenshots first: Print works everywhere, and a selection takes the keyboard
		if k.down && (!k.repeat || shot_selecting()) && shot_key(k.scancode, k.mod) {
			if int(k.scancode) < len(input.consumed) do input.consumed[k.scancode] = true
			return
		}
		// the booth's drawer launcher, while open, takes every key (repeats too)
		if drawers_key(k.scancode, k.key, k.mod, k.down) {
			if int(k.scancode) < len(input.consumed) do input.consumed[k.scancode] = true
			return
		}
		if k.repeat do return // clients implement key repeat themselves
		if k.down && k.scancode == .ESCAPE && gun_held() {
			gun_put_down()
			if int(k.scancode) < len(input.consumed) do input.consumed[k.scancode] = true
			return
		}
		sc := int(k.scancode)
		// Super+Space opens the launcher, whichever key MOD is. Alt+Space: nested (in an
		// SDL window, where the host keeps Super) the launcher too; as its own session it
		// cycles the layout (dwindle, master, floating)
		if k.down && k.scancode == .SPACE && k.mod & (sdl.KMOD_CTRL | sdl.KMOD_SHIFT) == {} {
			gui, alt := k.mod & sdl.KMOD_GUI != {}, k.mod & sdl.KMOD_ALT != {}
			if gui != alt {
				if gui || base.backend == .Nested do drawers_launcher_toggle()
				else do tiling_toggle_layout()
				if sc < len(input.consumed) do input.consumed[sc] = true
				return
			}
		}
		if k.down && mod_held() && handle_keybind(k.scancode, k.mod & sdl.KMOD_SHIFT != {}) {
			if sc < len(input.consumed) do input.consumed[sc] = true
			return
		}
		if !k.down && sc < len(input.consumed) && input.consumed[sc] {
			input.consumed[sc] = false
			return
		}
		if u32(k.raw) >= input.raw_offset {
			seat_keyboard_key(u32(k.raw) - input.raw_offset, k.down)
		}

	case .MOUSE_MOTION:
		m := ev.motion
		input.mouse = {m.x, m.y}
		if gun_held() {
			// first-person aim: the motion turns the view, the pointer stays in the middle
			gun_look_motion(m.xrel, m.yrel)
			input.mouse = {f32(scene.output.x) * 0.5, f32(scene.output.y) * 0.5}
			input.mouse_moved = true
			return
		}
		if shot_mouse_motion(input.mouse) do return
		if input.orbit_drag {
			cam := &scene.camera
			cam.orbit.x -= m.xrel * 0.004
			cam.orbit.y = clamp(cam.orbit.y - m.yrel * 0.004, -1.2, 1.2)
		}
		input.mouse_moved = true
		physics_grab_update(camera_ray(input.mouse.x, input.mouse.y), input.mouse)
		editor_mouse_motion()
		tiling_drag_motion()

	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		b := ev.button
		input.mouse = {b.x, b.y}
		if shot_mouse_button(b.button, b.down, input.mouse) do return
		if gun_held() do input.mouse = {f32(scene.output.x) * 0.5, f32(scene.output.y) * 0.5}
		if gun_mouse_button(b.button, b.down) do return // the pistol in hand: shoot, or put it down
		if b.down && editor_mouse_down(b.button, mod_state() & sdl.KMOD_SHIFT != {}) do return
		if !b.down && editor_mouse_up(b.button) do return
		// Docked: MOD+left drag moves (floating) or swaps (tiled) the window under the
		// pointer, MOD+right drag resizes it. Releasing any button ends a drag, including
		// one a client started (xdg_toplevel.move/resize).
		if !b.down && tiling_dragging() {
			tiling_end_drag()
			if b.button == sdl.BUTTON_LEFT || b.button == sdl.BUTTON_RIGHT do seat_pointer_button(BTN_LEFT if b.button == sdl.BUTTON_LEFT else BTN_RIGHT, false)
			return
		}
		if b.down && mod_held() && camera_settled() && (b.button == sdl.BUTTON_LEFT || b.button == sdl.BUTTON_RIGHT) {
			ray := camera_ray(input.mouse.x, input.mouse.y)
			if w, _, _, ok := scene_pick_window(ray); ok && tiling_begin_drag(w, b.button == sdl.BUTTON_RIGHT) do return
		}
		// loose objects (booth overview): press grabs, drag carries, release throws; a
		// click without dragging knocks the object
		if b.button == sdl.BUTTON_LEFT {
			ray := camera_ray(input.mouse.x, input.mouse.y)
			if !b.down && drawers_grab_release() do return
			if !b.down && physics_grab_end(ray) do return
			if b.down && !mod_held() && !camera_settled() {
				pointer_update()
				if physics.hover >= 0 {
					if _, t := physics_pick(ray); t > 0 do physics_grab_begin(physics.hover, ray, t, input.mouse)
					return
				}
			}
		}
		if b.button == sdl.BUTTON_RIGHT && b.down && !mod_held() && drawers_right_click() do return
		if b.button == sdl.BUTTON_RIGHT && b.down && !mod_held() && bt_view_active() && booth.hover < 0 {
			bt_leave() // a right click off the controls zooms back out
			return
		}
		if b.button == sdl.BUTTON_RIGHT && b.down && !mod_held() && booth_turn(booth.hover, -1) do return // a knob turned back
		if b.button == sdl.BUTTON_RIGHT && (input.orbit_drag || b.down && mod_held()) {
			input.orbit_drag = b.down
			return
		}
		button: u32
		switch b.button {
		case 1: button = BTN_LEFT
		case 2: button = BTN_MIDDLE
		case 3: button = BTN_RIGHT
		case 4: button = 0x113 // BTN_SIDE
		case 5: button = 0x114 // BTN_EXTRA
		case:   return
		}
		if b.down do click_at_pointer()
		seat_pointer_button(button, b.down)

	case .MOUSE_WHEEL:
		if shot_selecting() do return
		if gun_held() do return // aiming: no zooming or scrolling out of position
		wh := ev.wheel
		x, y := wh.x, wh.y
		if wh.direction == .FLIPPED do x, y = -x, -y
		// over a knob that turns both ways (DOT): the wheel turns it
		if y != 0 && booth_turn(booth.hover, 1 if y > 0 else -1) do return
		if mod_held() || editor.active {
			scene.camera.zoom = clamp(scene.camera.zoom * (1 - y * 0.08), 0.4, 6)
		} else {
			seat_pointer_axis({x, -y})
		}
	}
}

// A press: use the prop under the pointer (booth), focus (and fly to) the window under
// it, or poke a monitor.
click_at_pointer :: proc() {
	pointer_update()
	if s, _ := layer_at({f64(input.mouse.x), f64(input.mouse.y)}, .Top, .Overlay); s != nil do return // the seat delivers it
	if frame_click(input.mouse) do return // a part of the docked TV's frame
	ray := camera_ray(input.mouse.x, input.mouse.y)
	w, _, wt, over_window := scene_pick_window(ray)
	if !camera_settled() && drawers_click_tile() do return
	if !camera_settled() {
		if p, pt := booth_pick(ray); p >= 0 && (!over_window || pt < wt) {
			booth_click(p)
			return
		}
	}
	if over_window {
		tiling_focus_window(w) // click to focus
	} else {
		scene_click_hotspot(scene_pick_hotspot(ray, max(f32)))
	}
}

// Re-projects the mouse into the scene: which window (and pixel) or prop is under it.
pointer_update :: proc() {
	if gun_held() {
		// aiming: nothing under the crosshair is hovered, and windows lose the pointer
		seat_pointer_motion({}, {})
		booth.hover = -1
		scene.hover_hotspot = -1
		physics.hover = -1
		return
	}
	ray := camera_ray(input.mouse.x, input.mouse.y)
	// layer surfaces on top (bars, launchers) take the pointer first
	mp := [2]f64{f64(input.mouse.x), f64(input.mouse.y)}
	if s, local := layer_at(mp, .Top, .Overlay); s != nil {
		seat_pointer_motion_surface(s, local)
		scene.hover_hotspot = -1
		booth.hover = -1
		return
	}
	// the docked TV's frame: no window under it
	if frame_hover_update(input.mouse) {
		seat_pointer_motion({}, {})
		scene.hover_hotspot = -1
		physics.hover = -1
		return
	}
	w, px, wt, ok := scene_pick_window(ray)
	if !ok && camera_settled() {
		if s, local := layer_at(mp, .Background, .Bottom); s != nil {
			seat_pointer_motion_surface(s, local)
			return
		}
	}
	booth.hover = -1
	physics.hover = -1
	if !camera_settled() {
		p, pt := booth_pick(ray)
		// a loose object in front of the prop (or window) wins
		if o, ot := physics_pick(ray); o >= 0 && (p < 0 || ot < pt) && (!ok || ot < wt) {
			physics.hover = o
			seat_pointer_motion({}, {})
			scene.hover_hotspot = -1
			return
		}
		booth.hover = p if p >= 0 && (!ok || pt < wt) else -1
		if booth.hover >= 0 {
			seat_pointer_motion({}, {})
			scene.hover_hotspot = -1
			return
		}
	}
	if ok {
		tiling_hover_window(w) // focus follows the mouse
		seat_pointer_motion(w, px)
		scene.hover_hotspot = -1
	} else {
		seat_pointer_motion({}, {})
		// TVs are targets only in the overview; docked, the pointer belongs to the windows.
		scene.hover_hotspot = scene_pick_hotspot(ray, max(f32)) if scene.current < 0 else -1
	}
}

// Hide the host cursor while the client draws its own (see ui.odin `cursor`); otherwise
// pick a system cursor: a client's named shape (wp_cursor_shape), move/resize arrows while
// dragging a window, a pointing hand over props and monitors, or the arrow.
update_host_cursor :: proc() {
	if base.backend == .Drm do return // ui.odin draws the cursor (xcursor.odin)
	seat := &comp.seat
	client_cursor := seat.pointer_focus != nil && (seat.cursor_hidden || seat.cursor_surface != nil)
	want_host := !client_cursor
	if want_host != input.host_cursor {
		if want_host do _ = sdl.ShowCursor()
		else do _ = sdl.HideCursor()
		input.host_cursor = want_host
	}
	if !want_host do return
	shape := cursor_wanted_shape()
	if shape != input.host_shape || input.cursors[shape] == nil {
		if input.cursors[shape] == nil do input.cursors[shape] = sdl.CreateSystemCursor(shape)
		_ = sdl.SetCursor(input.cursors[shape])
		input.host_shape = shape
	}
}

// The cursor WC itself shows (when the client under the pointer has not set its own): a
// client's named shape (wp_cursor_shape), move/resize arrows while dragging a window, a
// pointing hand over props and monitors, or the arrow.
cursor_wanted_shape :: proc() -> sdl.SystemCursor {
	seat := &comp.seat
	shape := sdl.SystemCursor.DEFAULT
	switch {
	case shot_selecting(), gun_held():
		shape = .CROSSHAIR
	case tiling_dragging():
		shape = .MOVE if drag.kind != .Resize else .NWSE_RESIZE
	case seat.pointer_focus != nil && seat.cursor_shape != 0:
		shape = cursor_shape_to_sdl(seat.cursor_shape)
	case physics_grabbing():
		shape = .MOVE
	case physics.hover >= 0:
		shape = .POINTER
	case booth.hover >= 0 || scene.hover_hotspot >= 0:
		shape = .POINTER
	}
	return shape
}

// wp_cursor_shape_device_v1 shapes -> the nearest SDL system cursor.
cursor_shape_to_sdl :: proc(shape: u32) -> sdl.SystemCursor {
	switch shape {
	case 4, 16:       return .POINTER   // pointer, grab
	case 5:           return .PROGRESS
	case 6:           return .WAIT
	case 7, 8:        return .CROSSHAIR // cell, crosshair
	case 9, 10:       return .TEXT
	case 13, 17, 32, 36: return .MOVE   // move, grabbing, all-scroll, all-resize
	case 14, 15:      return .NOT_ALLOWED
	case 18:          return .E_RESIZE
	case 19:          return .N_RESIZE
	case 20:          return .NE_RESIZE
	case 21:          return .NW_RESIZE
	case 22:          return .S_RESIZE
	case 23:          return .SE_RESIZE
	case 24:          return .SW_RESIZE
	case 25:          return .W_RESIZE
	case 26, 30:      return .EW_RESIZE
	case 27, 31:      return .NS_RESIZE
	case 28:          return .NESW_RESIZE
	case 29:          return .NWSE_RESIZE
	}
	return .DEFAULT
}
