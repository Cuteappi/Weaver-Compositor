// Keyboards, mice and touchpads on a VT, through libinput (with libudev finding the
// devices, and the seat opening them: session.odin).
//
// libinput does what every desktop needs from raw evdev: pointer acceleration, touchpad
// gestures (one finger moves, two scroll, tap to click, clickpad buttons by finger count,
// palm and disable-while-typing), high-resolution wheels and hotplug. We turn its events
// into the same SDL events the nested backend gets, so handle_event in main.odin drives
// everything (keybinds, the scene, the Wayland seat).
package platform

import "wc:base"

import "core:c"
import "core:log"
import "core:os"
import "core:strconv"
import "core:sys/linux"
import sdl "vendor:sdl3"
import li "packages:bindings/libinput"
import "packages:bindings/xkb"

@(private = "file") KEY_BACKSPACE  :: 14
@(private = "file") KEY_LEFTCTRL   :: 29
@(private = "file") KEY_LEFTSHIFT  :: 42
@(private = "file") KEY_RIGHTSHIFT :: 54
@(private = "file") KEY_LEFTALT    :: 56
@(private = "file") KEY_F1         :: 59
@(private = "file") KEY_F10        :: 68
@(private = "file") KEY_F11        :: 87
@(private = "file") KEY_F12        :: 88
@(private = "file") KEY_RIGHTCTRL  :: 97
@(private = "file") KEY_RIGHTALT   :: 100
@(private = "file") KEY_LEFTMETA   :: 125
@(private = "file") KEY_RIGHTMETA  :: 126
@(private = "file") BTN_MOUSE      :: 0x110

Input_Drm :: struct {
	udev:    ^li.Udev,
	li:      ^li.Libinput,
	mods:    sdl.Keymod,
	speed:   f64,  // libinput's pointer speed, -1..1
	tap:     bool,
	natural: bool,
	// key repeat for WC's own keys (libinput does not repeat; apps repeat by themselves)
	rep_code: u32,
	rep_next: u64, // when the next repeat is due (ns); 0 = no key repeating
}

input_drm: Input_Drm

@(private = "file")
interface := li.Interface {
	// libinput asks for device nodes as it finds them: the seat opens them for us
	open_restricted = proc "c" (path: cstring, flags: c.int, user_data: rawptr) -> c.int {
		context = base.g_context
		fd, ok := session_open_device(string(path), transmute(linux.Open_Flags)u32(flags) + {.CLOEXEC})
		return c.int(fd) if ok else -c.int(linux.Errno.EACCES)
	},
	close_restricted = proc "c" (fd: c.int, user_data: rawptr) {
		context = base.g_context
		session_close_device(linux.Fd(fd))
	},
}

// Starts libinput on our seat: it opens every input device and watches for new ones.
input_drm_init :: proc() -> bool {
	input_drm.speed = clamp(strconv.parse_f64(os.get_env("WC_POINTER_SPEED", context.temp_allocator)) or_else 0, -1, 1)
	input_drm.tap = os.get_env("WC_TAP", context.temp_allocator) != "0"
	input_drm.natural = os.get_env("WC_NATURAL_SCROLL", context.temp_allocator) == "1"
	input_drm.udev = li.udev_new()
	if input_drm.udev == nil {
		log.error("udev_new failed: no input devices")
		return false
	}
	input_drm.li = li.udev_create_context(&interface, nil, input_drm.udev)
	if input_drm.li == nil {
		log.error("libinput_udev_create_context failed: no input devices")
		return false
	}
	if li.udev_assign_seat(input_drm.li, "seat0") != 0 {
		log.error("libinput could not take seat0's devices")
		return false
	}
	input_drm_dispatch() // the device-added events
	return true
}

input_drm_shutdown :: proc() {
	if input_drm.li != nil do li.unref(input_drm.li)
	if input_drm.udev != nil do li.udev_unref(input_drm.udev)
	input_drm = {}
}

input_drm_fd :: proc() -> linux.Fd {
	return linux.Fd(li.get_fd(input_drm.li)) if input_drm.li != nil else -1
}

// Our VT went to the background: libinput lets go of the devices, and we of every key.
input_drm_suspend :: proc() {
	input_drm.mods = {}
	input_drm.rep_next = 0
	hooks.release_all() // the compositor lets go of every key and button
	input.orbit_drag = false
	input.consumed = {}
	if input_drm.li != nil do li.suspend(input_drm.li)
}

input_drm_resume :: proc() {
	if input_drm.li != nil do li.resume(input_drm.li)
}

input_drm_dispatch :: proc() {
	if input_drm.li == nil do return
	defer key_repeat_tick()
	li.dispatch(input_drm.li)
	for {
		e := li.get_event(input_drm.li)
		if e == nil do break
		defer li.event_destroy(e)
		#partial switch li.event_get_type(e) {
		case .Device_Added:
			configure_device(li.event_get_device(e))
		case .Keyboard_Key:
			k := li.event_get_keyboard_event(e)
			input_key(li.event_keyboard_get_key(k), li.event_keyboard_get_key_state(k) != 0)
		case .Pointer_Motion:
			p := li.event_get_pointer_event(e)
			input_motion({f32(li.event_pointer_get_dx(p)), f32(li.event_pointer_get_dy(p))})
		case .Pointer_Motion_Absolute:
			p := li.event_get_pointer_event(e)
			size := hooks.screen_size()
			x := f32(li.event_pointer_get_absolute_x_transformed(p, u32(size.x)))
			y := f32(li.event_pointer_get_absolute_y_transformed(p, u32(size.y)))
			input_motion({x, y} - input.mouse)
		case .Pointer_Button:
			p := li.event_get_pointer_event(e)
			input_button(li.event_pointer_get_button(p), li.event_pointer_get_button_state(p) != 0)
		case .Pointer_Scroll_Wheel, .Pointer_Scroll_Finger, .Pointer_Scroll_Continuous:
			// wheels in 1/120ths of a notch; fingers and trackballs in pointer units (15 a notch)
			p := li.event_get_pointer_event(e)
			wheel := li.event_get_type(e) == .Pointer_Scroll_Wheel
			steps: [2]f32
			for axis in li.Pointer_Axis {
				if li.event_pointer_has_axis(p, axis) == 0 do continue
				v := li.event_pointer_get_scroll_value_v120(p, axis) / 120 if wheel else li.event_pointer_get_scroll_value(p, axis) / 15
				steps[0 if axis == .Scroll_Horizontal else 1] = f32(v)
			}
			input_scroll(steps)
		}
	}
}

// New devices get our settings: tap to click, natural scrolling, pointer speed, and
// disable-while-typing on touchpads.
@(private = "file")
configure_device :: proc(d: ^li.Device) {
	if li.device_config_tap_get_finger_count(d) > 0 {
		li.device_config_tap_set_enabled(d, li.CONFIG_ENABLED if input_drm.tap else li.CONFIG_DISABLED)
	}
	if li.device_config_scroll_has_natural_scroll(d) != 0 {
		li.device_config_scroll_set_natural_scroll_enabled(d, li.CONFIG_ENABLED if input_drm.natural else li.CONFIG_DISABLED)
	}
	if li.device_config_accel_is_available(d) != 0 do li.device_config_accel_set_speed(d, input_drm.speed)
	if li.device_config_dwt_is_available(d) != 0 do li.device_config_dwt_set_enabled(d, li.CONFIG_ENABLED)
	kind := "keyboard"
	if li.device_has_capability(d, .Pointer) != 0 do kind = "touchpad" if li.device_config_tap_get_finger_count(d) > 0 else "pointer"
	else if li.device_has_capability(d, .Keyboard) == 0 do kind = "other"
	log.infof("input: %s (%s)", li.device_get_name(d), kind)
}

// ---------------------------------------------------------------------------- to SDL events

// Tests replace where the synthesized events go.
input_drm_sink: proc(ev: ^sdl.Event)

@(private = "file")
dispatch_event :: proc(ev: ^sdl.Event) {
	if input_drm_sink != nil {
		input_drm_sink(ev)
		return
	}
	if input.scripted do return
	hooks.event(ev)
	input.last_activity = time_ns()
}

input_motion :: proc(delta: [2]f32) {
	size := hooks.screen_size()
	w, h := size.x, size.y
	old := input.mouse
	p := [2]f32{clamp(old.x + delta.x, 0, w - 1), clamp(old.y + delta.y, 0, h - 1)}
	ev: sdl.Event
	// xrel / yrel: the device's own movement, even against the screen's edge (aiming the
	// pistol turns the view by it)
	ev.motion = {type = .MOUSE_MOTION, x = p.x, y = p.y, xrel = delta.x, yrel = delta.y}
	dispatch_event(&ev)
}

// An evdev button code (BTN_LEFT...) -> SDL's 1 left, 2 middle, 3 right, 4 side, 5 extra.
input_button :: proc(code: u32, down: bool) {
	BUTTONS := [8]u8{1, 3, 2, 4, 5, 0, 0, 0}
	if code < BTN_MOUSE || code >= BTN_MOUSE + 8 || BUTTONS[code - BTN_MOUSE] == 0 do return
	ev: sdl.Event
	ev.button = {type = .MOUSE_BUTTON_DOWN if down else .MOUSE_BUTTON_UP, button = BUTTONS[code - BTN_MOUSE], down = down, clicks = 1, x = input.mouse.x, y = input.mouse.y}
	dispatch_event(&ev)
}

// steps in wheel notches, libinput's direction (positive: right, down) -> SDL's (y up).
input_scroll :: proc(steps: [2]f32) {
	if steps == {} do return
	ev: sdl.Event
	ev.wheel = {type = .MOUSE_WHEEL, x = steps.x, y = -steps.y, direction = .NORMAL, mouse_x = input.mouse.x, mouse_y = input.mouse.y}
	dispatch_event(&ev)
}

@(private = "file")
modifier_of :: proc(code: u32) -> sdl.Keymod {
	switch code {
	case KEY_LEFTSHIFT:  return {.LSHIFT}
	case KEY_RIGHTSHIFT: return {.RSHIFT}
	case KEY_LEFTCTRL:   return {.LCTRL}
	case KEY_RIGHTCTRL:  return {.RCTRL}
	case KEY_LEFTALT:    return {.LALT}
	case KEY_RIGHTALT:   return {.RALT}
	case KEY_LEFTMETA:   return {.LGUI}
	case KEY_RIGHTMETA:  return {.RGUI}
	}
	return {}
}

// An evdev key code. (libinput sends no repeats: clients repeat keys themselves.)
input_key :: proc(code: u32, down: bool) {
	if m := modifier_of(code); m != {} {
		if down do input_drm.mods += m
		else do input_drm.mods -= m
	}
	// the session's own keys, before anything else sees them
	if down && input_drm.mods & sdl.KMOD_CTRL != {} && input_drm.mods & sdl.KMOD_ALT != {} {
		switch code {
		case KEY_F1 ..= KEY_F10:
			session_switch_vt(code - KEY_F1 + 1)
			return
		case KEY_F11, KEY_F12:
			session_switch_vt(code - KEY_F11 + 11)
			return
		case KEY_BACKSPACE:
			// Ctrl+Alt+Backspace: log out (back to the login screen)
			log.info("Ctrl+Alt+Backspace: logging out")
			input.quit = true
			return
		}
	}
	// a held key repeats: remember it (modifiers do not repeat)
	if down && modifier_of(code) == {} {
		_, delay := hooks.key_repeat()
		input_drm.rep_code = code
		input_drm.rep_next = time_ns() + u64(delay) * 1_000_000
	} else if !down && code == input_drm.rep_code {
		input_drm.rep_next = 0
	}
	key_event(code, down, repeat = false)
}

// Repeats the held key while it is due (called with input_drm_dispatch).
@(private = "file")
key_repeat_tick :: proc() {
	if input_drm.rep_next == 0 do return
	rate, _ := hooks.key_repeat()
	if rate <= 0 {
		input_drm.rep_next = 0
		return
	}
	now := time_ns()
	for n := 0; now >= input_drm.rep_next && n < 4; n += 1 {
		key_event(input_drm.rep_code, true, repeat = true)
		input_drm.rep_next += 1_000_000_000 / u64(rate)
	}
	if now >= input_drm.rep_next do input_drm.rep_next = now + 1_000_000_000 / u64(rate) // fell behind: no burst
}

@(private = "file")
key_event :: proc(code: u32, down, repeat: bool) {
	sc := sdl.Scancode(EVDEV_TO_SDL[code]) if code < len(EVDEV_TO_SDL) else .UNKNOWN
	ev: sdl.Event
	ev.key = {
		type = .KEY_DOWN if down else .KEY_UP, scancode = sc, key = keycode_of(code, sc),
		mod = input_drm.mods, raw = u16(code), down = down, repeat = repeat,
	}
	dispatch_event(&ev)
}

// SDL's keycode: the character the key makes unshifted in the keymap ('a', '1', ';'), else
// SDL's scancode-derived code.
@(private = "file")
keycode_of :: proc(code: u32, sc: sdl.Scancode) -> sdl.Keycode {
	if keymap := hooks.keymap(); keymap != nil {
		syms: [^]u32
		if xkb.keymap_key_get_syms_by_level(keymap, code + 8, 0, 0, &syms) > 0 {
			if cp := xkb.keysym_to_utf32(syms[0]); cp >= 0x20 && cp != 0x7f do return sdl.Keycode(cp)
		}
	}
	#partial switch sc {
	case .RETURN:    return sdl.K_RETURN
	case .ESCAPE:    return sdl.K_ESCAPE
	case .BACKSPACE: return sdl.K_BACKSPACE
	case .TAB:       return sdl.K_TAB
	}
	return sdl.Keycode(u32(sc) | 1 << 30)
}

mod_state :: proc() -> sdl.Keymod {
	return input_drm.mods if base.backend == .Drm else sdl.GetModState()
}

// Linux evdev key codes -> SDL scancodes (USB HID usages), for the keys a desktop uses.
@(private = "file")
EVDEV_TO_SDL := [128]u16 {
	1 = 41, // Esc
	2 = 30, 3 = 31, 4 = 32, 5 = 33, 6 = 34, 7 = 35, 8 = 36, 9 = 37, 10 = 38, 11 = 39, // 1..0
	12 = 45, 13 = 46, 14 = 42, 15 = 43, // - = Backspace Tab
	16 = 20, 17 = 26, 18 = 8, 19 = 21, 20 = 23, 21 = 28, 22 = 24, 23 = 12, 24 = 18, 25 = 19, // q..p
	26 = 47, 27 = 48, 28 = 40, 29 = 224, // [ ] Enter LCtrl
	30 = 4, 31 = 22, 32 = 7, 33 = 9, 34 = 10, 35 = 11, 36 = 13, 37 = 14, 38 = 15, // a..l
	39 = 51, 40 = 52, 41 = 53, 42 = 225, 43 = 49, // ; ' ` LShift \
	44 = 29, 45 = 27, 46 = 6, 47 = 25, 48 = 5, 49 = 17, 50 = 16, // z..m
	51 = 54, 52 = 55, 53 = 56, 54 = 229, 55 = 85, 56 = 226, 57 = 44, 58 = 57, // , . / RShift KP* LAlt Space Caps
	59 = 58, 60 = 59, 61 = 60, 62 = 61, 63 = 62, 64 = 63, 65 = 64, 66 = 65, 67 = 66, 68 = 67, // F1..F10
	69 = 83, 70 = 71, // NumLock ScrollLock
	71 = 95, 72 = 96, 73 = 97, 74 = 86, 75 = 92, 76 = 93, 77 = 94, 78 = 87, // keypad
	79 = 89, 80 = 90, 81 = 91, 82 = 98, 83 = 99,
	86 = 100, 87 = 68, 88 = 69, // <> F11 F12
	96 = 88, 97 = 228, 98 = 84, 99 = 70, 100 = 230, // KPEnter RCtrl KP/ SysRq RAlt
	102 = 74, 103 = 82, 104 = 75, 105 = 80, 106 = 79, 107 = 77, 108 = 81, 109 = 78, 110 = 73, 111 = 76, // Home..Delete
	113 = 127, 114 = 129, 115 = 128, 119 = 72, // Mute VolDown VolUp Pause
	125 = 227, 126 = 231, 127 = 101, // LMeta RMeta Compose
}
