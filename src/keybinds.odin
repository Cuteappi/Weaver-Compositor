// The compositor's keybinds (MOD + a key).
package wc

import "core:log"

import "core:os"
import sdl "vendor:sdl3"

mod_held :: proc() -> bool {
	return mod_state() & input.mod != {}
}

// Compositor keybinds. Returns true if the key was handled (not sent to clients).
handle_keybind :: proc(sc: sdl.Scancode, shift: bool) -> bool {
	if script_keybind(sc, shift) do return true
	#partial switch sc {
	case .B:
		// MOD+B drops something into the street; MOD+SHIFT+B kicks everything about
		if shift do physics_explode({0, 0.2, 1.6}, 2.5, 6)
		else do booth_spawn()
	case .E:
		// MOD+E: the file manager (as in Hyprland); MOD+Shift+E: the booth's layout editor
		if shift {
			editor_toggle()
		} else {
			files := os.get_env("WC_FILES", context.temp_allocator)
			spawn(files if files != "" else "thunar")
		}
	case .W:
		// MOD+W: the code editor
		code := os.get_env("WC_CODE", context.temp_allocator)
		spawn(code if code != "" else "code")
	case .S:
		layout_save()
	case .RETURN:
		// MOD+Enter: the TV's MODE knob (plain or CRT); MOD+Shift+Enter: promote the window
		if shift do tiling_promote()
		else if scene.current >= 0 do screen_cycle_effect(&scene.workspaces[scene.current].screen)
	case ._1, ._2, ._3, ._4, ._5, ._6, ._7, ._8, ._9:
		i := int(sc) - int(sdl.Scancode._1)
		// MOD+Alt+N sends the focused window there (MOD+Shift+N when MOD is Alt itself)
		alt := mod_state() & sdl.KMOD_ALT != {}
		send := alt && input.mod != sdl.KMOD_ALT || shift && input.mod == sdl.KMOD_ALT
		if send {
			tiling_send_to(i)
		} else {
			for i >= len(scene.workspaces) && workspace_create() >= 0 {}
			if i < len(scene.workspaces) do scene_go_to(i)
		}
	case .LEFT, .H, .RIGHT, .L, .UP, .K, .DOWN, .J:
		dir: [2]f32
		#partial switch sc {
		case .LEFT, .H:  dir = {-1, 0}
		case .RIGHT, .L: dir = {1, 0}
		case .UP, .K:    dir = {0, -1}
		case .DOWN, .J:  dir = {0, 1}
		}
		if shift do tiling_swap_dir(dir)
		else do tiling_focus_dir(dir)
	case .SPACE:
		// Super+Space: the launcher; Alt+Space: the layout (see handle_event: Alt+Space
		// works when MOD is Super too)
		if mod_state() & sdl.KMOD_GUI != {} do drawers_launcher_toggle()
		else do tiling_toggle_layout()
	case .D:
		// the booth's drawers are the launcher
		drawers_launcher_toggle()
	case .F:
		if shift do tiling_toggle_maximize()
		else do tiling_toggle_fullscreen()
	case .V:
		tiling_toggle_floating()
	case .LEFTBRACKET:
		tiling_resize(-0.05)
	case .RIGHTBRACKET:
		tiling_resize(0.05)
	case ._0, .GRAVE:
		scene_go_to(-1)
	case .TAB:
		n := len(scene.workspaces)
		step := -1 if shift else 1
		scene_go_to(((max(scene.current, 0) + step) % n + n) % n)
	case .Q:
		// MOD+Q: a terminal ($WC_TERMINAL, default foot)
		term := os.get_env("WC_TERMINAL", context.temp_allocator)
		spawn(term if term != "" else "foot")
	case .C:
		// MOD+C: close the focused window
		if scene.current >= 0 do window_close(ws_focused_window(&scene.workspaces[scene.current]))
	case .PERIOD:
		// MOD+. / MOD+,: the TV's DOT knob up / down (the CRT's pixel size)
		if scene.current >= 0 do screen_step_dot(&scene.workspaces[scene.current].screen, 1)
	case .COMMA:
		if scene.current >= 0 do screen_step_dot(&scene.workspaces[scene.current].screen, -1)
	case .G:
		// MOD+G: pick up / put down the pistol; MOD+Shift+G: new glass (clears the bullet
		// holes on this TV, or on all of them in the booth)
		if shift do gun_clear_holes(scene.current)
		else if gun_held() do gun_put_down()
		else do gun_pick_up()
	case .R:
		scene.camera.orbit = {}
		scene.camera.zoom = 1
	case .P:
		// MOD+P: a screenshot (like Print); MOD+Shift+P: the frame-rate overlay
		if shift do perf_toggle()
		else do shot_full()
	case .M:
		// MOD+M: quit WC (as a login session: log out, back to the login screen)
		log.info("MOD+M: quitting")
		input.quit = true
	case .ESCAPE:
		if shift do input.quit = true
		else do return false
	case:
		return false
	}
	return true
}
