// Scripted actions (--at T action): what demos and automated checks drive WC with, and the
// key events that type text.
package wc

import "core:log"
import "core:strconv"
import "core:strings"
import sdl "vendor:sdl3"

Timed_Action :: struct {
	at:     f32,
	action: string,
}

run_action :: proc(action: string, typed: ^[dynamic]Key_Event) {
	log.debugf("action %q", action)
	switch {
	case strings.has_prefix(action, "shot:"):
		screenshot_request(action[5:])
	case strings.has_prefix(action, "ws:"):
		n := strconv.parse_int(action[3:]) or_else 1
		for n - 1 >= len(scene.workspaces) && workspace_create() >= 0 {}
		if n >= 1 && n <= len(scene.workspaces) do scene_go_to(n - 1)
	case action == "edit":
		editor_toggle()
	case action == "save":
		layout_save()
	case strings.has_prefix(action, "drag:"):
		// drag:X0,Y0,X1,Y1 (editor): press at the first point, release at the second.
		p := strings.split(action[5:], ",", context.temp_allocator)
		if len(p) == 4 {
			v: [4]f32
			for i in 0 ..< 4 do v[i] = f32(strconv.parse_f64(p[i]) or_else 0)
			input.mouse = {v[0], v[1]}
			editor_mouse_down(1, false)
			input.mouse = {v[2], v[3]}
			editor_mouse_motion()
			editor_mouse_up(1)
		}
	case action == "overview":
		scene_go_to(-1)
	case strings.has_prefix(action, "cam:"):
		// cam:EX,EY,EZ,TX,TY,TZ places the camera (for inspecting the scene)
		p := strings.split(action[4:], ",", context.temp_allocator)
		if len(p) == 6 {
			v: [6]f32
			for i in 0 ..< 6 do v[i] = f32(strconv.parse_f64(p[i]) or_else 0)
			scene.camera.eye = {v[0], v[1], v[2]}
			scene.camera.target = {v[3], v[4], v[5]}
			scene.camera.up = {0, 1, 0}
			scene.camera.flying = false
			scene.camera.free = true
		}
	case strings.has_prefix(action, "wdrag:"):
		// wdrag:X0,Y0,X1,Y1[,r]: MOD+drag a window (left = move/swap, r = resize)
		p := strings.split(action[6:], ",", context.temp_allocator)
		if len(p) >= 4 {
			v: [4]f32
			for i in 0 ..< 4 do v[i] = f32(strconv.parse_f64(p[i]) or_else 0)
			input.mouse = {v[0], v[1]}
			if w, _, _, ok := scene_pick_window(camera_ray(v[0], v[1])); ok && tiling_begin_drag(w, len(p) > 4) {
				input.mouse = {v[2], v[3]}
				tiling_drag_motion()
				tiling_end_drag()
			}
		}
	case strings.has_prefix(action, "key:"):
		// key:[shift+]NAME runs a compositor keybind, e.g. key:space, key:shift+return
		name := action[4:]
		shift := strings.has_prefix(name, "shift+")
		if shift do name = name[6:]
		sc := sdl.GetScancodeFromName(strings.clone_to_cstring(name, context.temp_allocator))
		if sc == .UNKNOWN do log.warnf("unknown key %q", name)
		else do handle_keybind(sc, shift)
	case strings.has_prefix(action, "prop:"):
		// prop:NAME operates a booth prop as if clicked (a name prefix is enough)
		if i := booth_prop_by_name(action[5:]); i >= 0 do booth_click(i)
		else do log.warnf("no prop %q", action[5:])
	case strings.has_prefix(action, "exec:"):
		spawn(action[5:])
	case strings.has_prefix(action, "output:"):
		// output:NAME acts as if only that port had a monitor (output: alone: the real
		// ports again), as a hotplug would: tests moving the picture without cables
		kms_simulate_hotplug(action[7:])
	case strings.has_prefix(action, "type:"):
		// escapes: \n Enter, \t Tab, \e Escape, \\ backslash
		text, _ := strings.replace_all(action[5:], "\\\\", "\x00", context.temp_allocator)
		text, _ = strings.replace_all(text, "\\n", "\n", context.temp_allocator)
		text, _ = strings.replace_all(text, "\\t", "\t", context.temp_allocator)
		text, _ = strings.replace_all(text, "\\e", "\x1b", context.temp_allocator)
		text, _ = strings.replace_all(text, "\x00", "\\", context.temp_allocator)
		// (the booth's drawer launcher, while open, gets it as its search)
		if !drawers_type(text) do keys_for_text(text, typed)
	case strings.has_prefix(action, "press:"):
		// press:NAME a plain key (no MOD) for the drawer launcher: press:right, press:down
		sc := sdl.GetScancodeFromName(strings.clone_to_cstring(action[6:], context.temp_allocator))
		if sc == .UNKNOWN || !drawers_key(sc, 0, {}, true) do log.warnf("press: %q went nowhere", action[6:])
	case strings.has_prefix(action, "screenshot:"):
		switch action[11:] {
		case "full":   shot_full()
		case "freeze": shot_begin(freeze = true)
		case "live":   shot_begin(freeze = false)
		case:          log.warnf("screenshot: full, freeze or live, not %q", action[11:])
		}
	case strings.has_prefix(action, "select:"):
		p := strings.split(action[7:], ",", context.temp_allocator)
		if len(p) == 4 {
			v: [4]f32
			for i in 0 ..< 4 do v[i] = f32(strconv.parse_f64(p[i]) or_else 0)
			shot_mouse_button(sdl.BUTTON_LEFT, true, {v[0], v[1]})
			shot_mouse_motion({v[2], v[3]})
			shot_mouse_button(sdl.BUTTON_LEFT, false, {v[2], v[3]})
		}
	case action == "dockdebug":
		if scene.current >= 0 do dock_debug(&scene.workspaces[scene.current].screen)
	case strings.has_prefix(action, "look:"):
		// look:DX,DY turns the pistol's aim as if the mouse moved DX, DY pixels
		p := strings.split(action[5:], ",", context.temp_allocator)
		if len(p) == 2 {
			if !gun_held() do gun_pick_up()
			gun_look_motion(f32(strconv.parse_f64(p[0]) or_else 0), f32(strconv.parse_f64(p[1]) or_else 0))
		}
	case strings.has_prefix(action, "fire:"):
		// fire:X,Y shoots the pistol at output pixel X,Y (picking it up first)
		p := strings.split(action[5:], ",", context.temp_allocator)
		if len(p) == 2 {
			if !gun_held() do gun_pick_up()
			gun_fire_ray(camera_ray(f32(strconv.parse_f64(p[0]) or_else 0), f32(strconv.parse_f64(p[1]) or_else 0)))
		}
	case strings.has_prefix(action, "click:"):
		parts := strings.split(action[6:], ",", context.temp_allocator)
		if len(parts) == 2 {
			input.mouse = {f32(strconv.parse_f64(parts[0]) or_else 0), f32(strconv.parse_f64(parts[1]) or_else 0)}
			// the pistol in hand takes the click, as a real one (events.odin): it shoots
			if gun_held() {
				gun_mouse_button(u8(sdl.BUTTON_LEFT), true)
				gun_mouse_button(u8(sdl.BUTTON_LEFT), false)
				break
			}
			pointer_update()
			click_at_pointer()
			seat_pointer_button(BTN_LEFT, true)
			seat_pointer_button(BTN_LEFT, false)
		}
	case strings.has_prefix(action, "down:"), strings.has_prefix(action, "move:"), strings.has_prefix(action, "up:"):
		// the left button pressed, moved while held, released (drag and drop tests)
		colon := strings.index_byte(action, ':')
		parts := strings.split(action[colon + 1:], ",", context.temp_allocator)
		if len(parts) == 2 {
			input.mouse = {f32(strconv.parse_f64(parts[0]) or_else 0), f32(strconv.parse_f64(parts[1]) or_else 0)}
			pointer_update()
			ray := camera_ray(input.mouse.x, input.mouse.y)
			switch action[:colon] {
			case "down":
				if !camera_settled() && physics.hover >= 0 {
					if _, t := physics_pick(ray); t > 0 do physics_grab_begin(physics.hover, ray, t, input.mouse)
					break
				}
				click_at_pointer()
				seat_pointer_button(BTN_LEFT, true)
			case "move":
				physics_grab_update(ray, input.mouse)
			case "up":
				if drawers_grab_release() do break
				if physics_grab_end(ray) do break
				seat_pointer_button(BTN_LEFT, false)
			}
		}
	case:
		log.warnf("unknown --at action %q", action)
	}
}

Key_Event :: struct {
	key:     u32,
	pressed: bool,
}

// US-layout ASCII -> evdev keycodes (with Shift where needed). Test/demo helper.
keys_for_text :: proc(text: string, out: ^[dynamic]Key_Event) {
	KEY_LEFTSHIFT :: 42
	plain := "1234567890-="
	row1 := "qwertyuiop[]"
	row2 := "asdfghjkl;'"
	row3 := "zxcvbnm,./"
	shifted := "!@#$%^&*()_+"
	for ch in text {
		key: u32
		shift := false
		c := ch
		if c >= 'A' && c <= 'Z' { shift = true; c += 32 }
		if idx := strings.index_rune(shifted, c); idx >= 0 { shift = true; c = rune(plain[idx]) }
		switch c {
		case '\n': key = 28
		case '\t': key = 15
		case 0x1b: key = 1
		case ' ':  key = 57
		case '|':  key = 43; shift = true
		case '\\': key = 43
		case '"':  key = 40; shift = true
		case ':':  key = 39; shift = true
		case '>':  key = 52; shift = true
		case '<':  key = 51; shift = true
		case '?':  key = 53; shift = true
		case '~':  key = 41; shift = true
		case '`':  key = 41
		case:
			rows := [4]string{plain, row1, row2, row3}
			bases := [4]u32{2, 16, 30, 44}
			for row, ri in rows {
				if idx := strings.index_rune(row, c); idx >= 0 { key = bases[ri] + u32(idx); break }
			}
		}
		if key == 0 do continue
		if shift do append(out, Key_Event{KEY_LEFTSHIFT, true})
		append(out, Key_Event{key, true}, Key_Event{key, false})
		if shift do append(out, Key_Event{KEY_LEFTSHIFT, false})
	}
}
