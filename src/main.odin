// WC: a gamified 3D Wayland compositor.
//
// Two backends, and in both WC is itself a Wayland server that apps connect to:
//   * nested: a window inside another compositor (SDL3 + Vulkan), the default when
//     WAYLAND_DISPLAY or DISPLAY is set;
//   * drm: run from a text console (a VT), WC drives the display itself (libdrm,
//     kms.odin), reads the keyboard and mouse through libinput (input_drm.odin), and gets
//     the devices from the seat (libseat, session.odin). Ctrl+Alt+F<n> switches VTs;
//     Ctrl+Alt+Backspace quits.
//
//   build/wc [--drm|--nested] [--exec CMD]... [--at SEC ACTION]... [--exit-after SEC]
//
// --at schedules a scripted action, for demos and automated checks:
//   shot:PATH   save a PNG of the frame     ws:N        fly to workspace N (1-based)
//   overview    fly to the overview          type:TEXT   type TEXT into the focused window
//   click:X,Y   left-click at output pixel X,Y   (type: understands \n \t \e \\)
//   edit        toggle the editor              drag:X0,Y0,X1,Y1  editor drag
//   save        save the editor layout         exec:CMD    launch a client
//   cam:EX,EY,EZ,TX,TY,TZ   place the camera (eye, target) for inspection
//   output:NAME             VT: as if only port NAME (eDP-1) were connected; output: undoes it
//   key:[shift+]NAME        run a compositor keybind (MOD+NAME)
//   press:NAME              a plain key for the booth's drawer launcher (press:right)
//   screenshot:full|freeze|live   Print / MOD+Shift+S / MOD+Shift+Alt+S
//   select:X0,Y0,X1,Y1      drag a screenshot region (X0 = X1: a click, the whole screen)
//
// Environment: WC_MOD=alt|super|ctrl (keybind modifier, default alt),
// WC_TERMINAL (default foot),
// WC_DRM_DEVICES / AQ_DRM_DEVICES (render GPU), WC_BACKEND=drm|nested. On a VT:
// WC_DRM_CONNECTOR=HDMI-A-1, WC_DRM_MODE=2560x1440@144, WC_POINTER_SPEED=1,
// WC_TAP=0 (no tap to click), WC_NATURAL_SCROLL=1.
package wc

import "wc:wayland"

import "wc:render"

import "packages:bindings/xkb"

import "wc:platform"

import "wc:base"

import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sync"
import "core:sys/posix"
import sdl "vendor:sdl3"
import "packages:wl"

main :: proc() {
	context.logger = log.create_console_logger(.Debug when ODIN_DEBUG else .Info, {.Level, .Terminal_Color, .Short_File_Path, .Line})
	theme_link() // the booth theme: its entry points, and WC's services handed to it (core/theme.odin)
	defer log.destroy_console_logger(context.logger) // runs last: later defers may still log
	base.g_context = context

	execs: [dynamic]string
	timeline: [dynamic]Timed_Action
	defer delete(execs)
	defer delete(timeline)
	exit_after := f32(-1)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		next :: proc(args: []string, i: ^int) -> string {
			i^ += 1
			if i^ >= len(args) do fmt.panicf("%s needs a value", args[i^ - 1])
			return args[i^]
		}
		switch args[i] {
		case "--exec":          append(&execs, next(args, &i))
		case "--exit-after":    exit_after = f32(strconv.parse_f64(next(args, &i)) or_else 5)
		case "--scripted-input": input.scripted = true // tests: ignore the host's mouse and keyboard
		case "--quit":          os.exit(quit_running()) // `weaver --quit`: log out of the running WC
		case "--drm":           os.set_env("WC_BACKEND", "drm")
		case "--nested":        os.set_env("WC_BACKEND", "nested")
		case "--at":
			at := f32(strconv.parse_f64(next(args, &i)) or_else 0)
			append(&timeline, Timed_Action{at, next(args, &i)})
		case:
			fmt.eprintfln("unknown argument %q", args[i])
			os.exit(2)
		}
	}

	// Nested inside a running compositor, or on our own on a VT?
	switch os.get_env("WC_BACKEND", context.temp_allocator) {
	case "drm":    base.backend = .Drm
	case "nested": base.backend = .Nested
	case:
		host := os.get_env("WAYLAND_DISPLAY", context.temp_allocator) != "" || os.get_env("DISPLAY", context.temp_allocator) != ""
		base.backend = .Nested if host else .Drm
	}

	// The keybind modifier. As a session of its own (on a VT) WC owns Super, like
	// Hyprland; nested inside Hyprland, Super is the host's, so it defaults to Alt.
	mod_env := os.get_env("WC_MOD", context.temp_allocator)
	if mod_env == "" do mod_env = "super" if base.backend == .Drm else "alt"
	switch mod_env {
	case "super": input.mod, input.mod_name = sdl.KMOD_GUI, "SUPER"
	case "ctrl":  input.mod, input.mod_name = sdl.KMOD_CTRL, "CTRL"
	case:         input.mod, input.mod_name = sdl.KMOD_ALT, "ALT"
	}

	sdl.SetHint(sdl.HINT_APP_ID, "wc")
	window: ^sdl.Window
	pw, ph: i32
	if base.backend == .Nested {
		if !sdl.Init({.VIDEO}) do log.panicf("SDL_Init: %s", sdl.GetError())
		window = sdl.CreateWindow("WC: 3D Wayland compositor", 1600, 900, {.RESIZABLE}) // WC drives Vulkan itself
		input.window = window
		if window == nil do log.panicf("SDL_CreateWindow: %s", sdl.GetError())
		// WC_FULLSCREEN=1: cover the host's output (nested, but with the whole screen)
		if os.get_env("WC_FULLSCREEN", context.temp_allocator) == "1" do sdl.SetWindowFullscreen(window, true)

		driver := string(sdl.GetCurrentVideoDriver())
		input.raw_offset = 8 if driver == "x11" else 0
		log.infof("host video driver: %s", driver)
	} else {
		log.info("no host compositor: driving the display from this VT")
		platform_hooks()
		if !session_init() do log.warn("no seat: opening the devices directly (needs root, or the video and input groups)")
	}
	defer sdl.Quit()
	defer if window != nil do sdl.DestroyWindow(window)
	defer session_shutdown() // after the renderer has let go of the GPU

	render_hooks()
	wayland_hooks()
	if !renderer_init(window) {
		log.error("cannot start the display; exiting")
		return
	}
	defer renderer_shutdown()
	defer shot_shutdown() // before the renderer: it may hold a texture

	if base.backend == .Nested {
		sdl.GetWindowSizeInPixels(window, &pw, &ph)
	} else {
		pw, ph = i32(r.swap_extent.width), i32(r.swap_extent.height)
		input.mouse = {f32(pw) / 2, f32(ph) / 2}
	}
	if !comp_init(pw, ph) do log.panic("failed to start the Wayland server")
	defer comp_shutdown()

	ui_init()
	if base.backend == .Drm && !input_drm_init() do log.warn("no keyboard or mouse: quit with --exit-after, or from another VT")
	defer if base.backend == .Drm do input_drm_shutdown()
	scene_init(pw, ph, input.mod_name)
	script_init()
	bt_init() // the BT LINK unit's Bluetooth worker
	defer bt_shutdown()
	defer script_shutdown()
	for cmd in execs do spawn(cmd)

	overlay: [dynamic]Draw
	defer delete(overlay)
	last := time_ns()
	start := last
	typed: [dynamic]Key_Event
	defer delete(typed)
	frames := 0
	fps_mark := last

	wl_fd := wl.event_loop_get_fd(comp.loop)
	idle_interval := u64(33_000_000)
	if v, ok := strconv.parse_int(os.get_env("WC_IDLE_FPS", context.temp_allocator)); ok {
		idle_interval = 1_000_000_000 / u64(v) if v > 0 else 1_000_000_000
	}
	// WC_TIMESCALE=0.25 plays every animation at a quarter speed (for inspecting them)
	time_scale := f32(strconv.parse_f64(os.get_env("WC_TIMESCALE", context.temp_allocator)) or_else 1)
	// SIGTERM (weaver --quit, the session ending), SIGINT and SIGHUP: shut down cleanly
	for sig in ([]posix.Signal{.SIGTERM, .SIGINT, .SIGHUP}) {
		posix.signal(sig, proc "c" (_: posix.Signal) { input.quit = true })
	}
	write_pidfile()
	defer remove_pidfile()
	for !input.quit {
		if base.backend == .Nested {
			ev: sdl.Event
			for sdl.PollEvent(&ev) {
				if input.scripted && is_input_event(ev.type) do continue
				handle_event(&ev)
				input.last_activity = time_ns()
			}
		} else {
			session_dispatch()   // VT switches
			kms_dispatch()       // page flips, monitors plugged in and out
			if kms_update_output() {
				// a different monitor, a different size: windows, docked views and clients follow
				scene_set_output(i32(kms.size.x), i32(kms.size.y))
				input.mouse = {clamp(input.mouse.x, 0, f32(kms.size.x) - 1), clamp(input.mouse.y, 0, f32(kms.size.y) - 1)}
			}
			input_drm_dispatch() // keyboard, mouse, touchpad (through handle_event)
		}
		elapsed := f32(time_ns() - start) / 1e9
		for len(timeline) > 0 && elapsed >= timeline[0].at {
			run_action(pop_front(&timeline).action, &typed)
			input.last_activity = time_ns()
		}
		if exit_after > 0 && elapsed >= exit_after do input.quit = true
		// Typed text goes through the real seat path, one key event per frame.
		if len(typed) > 0 {
			k := pop_front(&typed)
			seat_keyboard_key(k.key, k.pressed)
		}

		reap_children()
		comp_dispatch()
		theme_watch() // a rebuilt theme library is swapped in (theme_link.odin)

		// On a VT a frame can only be shown once the last one is on screen (the page flip
		// is our vsync), and not at all while another VT is in the foreground.
		if base.backend == .Drm && !kms_ready() {
			wait_for_events(wl_fd, 50 if !kms.active || kms.fd < 0 else 1 if kms.dry_run else 8)
			free_all(context.temp_allocator)
			continue
		}

		// Idle: docked, nothing typed, clicked or committed by a client for a second. The
		// screen is then mostly static windows, so render at WC_IDLE_FPS (default 30: the
		// booth's rain and neon keep moving) instead of the display rate, waiting on the
		// Wayland socket in between (a client update wakes us). WC_IDLE_FPS=0 renders only
		// on change: input, a client commit, or the clock's next second.
		now := time_ns()
		quiet := now - max(input.last_activity, comp.last_commit_ns) > 1_000_000_000
		if quiet && camera_settled() && !tiling_dragging() && len(typed) == 0 && comp.drag == nil && !physics_active() && !gun_animating() && !screencopy_wanted() && now - last < idle_interval {
			wait_for_events(wl_fd, 4)
			free_all(context.temp_allocator)
			continue
		}
		dt := clamp(f32(now - last) / 1e9, 0, 0.1) * time_scale
		last = now

		scene_handle_window_events()
		script_update(dt)
		scene_update(dt)
		shot_update()
		physics_update(dt)
		editor_update()
		if !editor.active && !shot_selecting() && (input.mouse_moved || scene.camera.flying) do pointer_update()
		input.mouse_moved = false

		screens_prepare()
		draws := scene_build_draws()
		scene_build_windows()
		clear(&overlay)
		scene_build_top(&overlay)
		ui_build(&overlay, dt)
		update_host_cursor()

		r.no_msaa = docked_workspace() >= 0 && !physics_grabbing() // docked: the screen fills the view
		rendered := frame_render(scene_frame_uniforms(), scene.refl_draws[:], draws, overlay[:], screens_tube_passes())
		if rendered {
			perf_frame()
			comp_frame_done(u32(now / 1_000_000), scene.build_seq)
			frame_begin()
		} else {
			// Nothing was shown (minimized, or the swapchain is being rebuilt): no frame
			// callbacks, so clients stop drawing too, and no spinning. Wait a little.
			wait_for_events(wl_fd, 16)
		}

		frames += 1
		if now - fps_mark >= 1_000_000_000 {
			if os.get_env("WC_FPS", context.temp_allocator) != "" do log.infof("%d fps (t=%.2f) cur=%d flying=%v eye=%v", frames, elapsed, scene.current, scene.camera.flying, scene.camera.eye)
			frames, fps_mark = 0, now
		}
		free_all(context.temp_allocator)
	}
}

// Sleeps until a client, an input device, the display or logind has something for us,
// or timeout_ms passes.
wait_for_events :: proc(wl_fd: i32, timeout_ms: i32) {
	fds := make([dynamic]linux.Poll_Fd, context.temp_allocator)
	append(&fds, linux.Poll_Fd{fd = linux.Fd(wl_fd), events = {.IN}})
	if base.backend == .Drm {
		if kms.fd >= 0 do append(&fds, linux.Poll_Fd{fd = kms.fd, events = {.IN}})
		if fd := kms_hotplug_fd(); fd >= 0 do append(&fds, linux.Poll_Fd{fd = fd, events = {.IN}})
		if session.ok do append(&fds, linux.Poll_Fd{fd = session_fd(), events = {.IN}})
		if fd := input_drm_fd(); fd >= 0 do append(&fds, linux.Poll_Fd{fd = fd, events = {.IN}})
	}
	linux.poll(fds[:], timeout_ms)
}

// ---------------------------------------------------------------------------- clients

// Collects exited clients. (Setting SIGCHLD to SIG_IGN instead would be inherited by
// every client across exec and break programs that waitpid() on their own children.)
//
// Only children WC started itself and registered (child_track: launched apps, Deck B's
// ffmpeg) are collected, each by its pid. Never waitpid(-1): other threads run programs
// of their own and wait for them (the Bluetooth worker's bluetoothctl, through
// os.process_exec). Collecting one of those here left its waiter with no child, and
// Odin's process_wait traps on that: it crashed the compositor.
//
// It also catches a launch that went to another display. Single-instance programs
// (Firefox-family browsers, Chromium and Electron apps, GApplications) look for a copy of
// themselves already running, over D-Bus or a socket in their profile, hand it "open a new
// window", and exit. If that copy is connected to another compositor (Hyprland on the
// other VT), the window opens there. All we see is our launch exiting cleanly without
// making a window, so we say that on the TV instead of doing nothing.
reap_children :: proc() {
	exited := make([dynamic][2]i32, context.temp_allocator) // pid, status
	{
		sync.guard(&base.children_lock)
		for i := len(base.children) - 1; i >= 0; i -= 1 {
			status: i32
			got := posix.waitpid(base.children[i], &status, {.NOHANG})
			if got == 0 do continue // still running
			if got == base.children[i] do append(&exited, [2]i32{i32(got), status})
			unordered_remove(&base.children, i) // exited, or not ours to wait for after all
		}
	}
	for e in exited {
		pid, status := posix.pid_t(e[0]), e[1]
		for &l, i in launches do if l.pid == pid {
			quick := time_ns() - l.at_ns < 10 * 1_000_000_000
			if quick && posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0 && comp.windows_opened == l.windows {
				l.pid = 0 // judged later: a wrapper may have forked the real program
				l.exited_ns = time_ns()
			} else {
				delete(l.name)
				unordered_remove(&launches, i)
			}
			break
		}
	}
	// Give a forked child a few seconds to open its window before calling it a hand-off.
	for i := len(launches) - 1; i >= 0; i -= 1 {
		l := &launches[i]
		if l.pid != 0 do continue
		if comp.windows_opened != l.windows {
			// opened after all
		} else if time_ns() - l.exited_ns < 3 * 1_000_000_000 {
			continue
		} else {
			log.warnf("%q exited without opening a window here: it probably handed the request to a copy already running on another display", l.name)
			script_toast(fmt.tprintf("%s is already open on another display", l.name), true)
		}
		delete(l.name)
		unordered_remove(&launches, i)
	}
}

Launch :: struct {
	pid:       posix.pid_t, // 0 once exited
	name:      string,
	at_ns:     u64,
	exited_ns: u64,
	windows:   u64, // comp.windows_opened at launch
}

launches: [dynamic]Launch

// Launches `cmd` through /bin/sh as a client of this compositor. posix_spawn (not
// fork + setenv) because we are multithreaded: after fork only async-signal-safe calls
// are allowed, and setenv may take a malloc lock another thread held.
spawn :: proc(cmd: string, name := "") {
	env := make([dynamic]cstring, context.temp_allocator)
	skip := []string{"WAYLAND_DISPLAY=", "WAYLAND_SOCKET=", "DISPLAY=", "GDK_BACKEND=", "QT_QPA_PLATFORM=", "SDL_VIDEO_DRIVER="}
	outer: for e := posix.environ; e[0] != nil; e = e[1:] {
		s := string(e[0])
		for prefix in skip do if strings.has_prefix(s, prefix) do continue outer
		append(&env, e[0])
	}
	append(&env, strings.clone_to_cstring(fmt.tprintf("WAYLAND_DISPLAY=%s", comp.socket), context.temp_allocator))
	// Keep toolkits on Wayland (and off the host's Xwayland).
	append(&env, "GDK_BACKEND=wayland", "QT_QPA_PLATFORM=wayland", "SDL_VIDEO_DRIVER=wayland", "MOZ_ENABLE_WAYLAND=1", "ELECTRON_OZONE_PLATFORM_HINT=wayland")
	if mesa_prime_hint() do append(&env, "DRI_PRIME=1")
	append(&env, nil)

	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(cmd, context.temp_allocator), nil}
	pid: posix.pid_t
	if err := posix.posix_spawn(&pid, "/bin/sh", nil, nil, raw_data(argv), raw_data(env)); err != .NONE {
		log.errorf("failed to launch %q: %v", cmd, err)
		return
	}
	log.infof("launched %q (pid %d)", cmd, pid)
	child_track(pid)
	label := name
	if label == "" {
		first, _, _ := strings.partition(strings.trim_space(cmd), " ")
		label = filepath.base(first)
	}
	append(&launches, Launch{pid = pid, name = strings.clone(label), at_ns = time_ns(), windows = comp.windows_opened})
}

// Hybrid laptops rendering on a dGPU Mesa cannot drive (NVIDIA's own driver): dma-buf
// feedback names that GPU, so Mesa's OpenGL would fall back to software rendering.
// DRI_PRIME=1 makes it render on the other GPU instead and share linear buffers, which
// we import. It is only set when our GPU is not the boot GPU: then DRI_PRIME=1 also keeps
// Vulkan apps (Mesa's device-select layer) on our GPU. An existing DRI_PRIME wins.
mesa_prime_hint :: proc() -> bool {
	@(static) decided, hint: bool
	if decided do return hint
	decided = true
	if os.get_env("DRI_PRIME", context.temp_allocator) != "" do return false
	read :: proc(minor: i64, file: string) -> string {
		data, err := os.read_entire_file_from_path(fmt.tprintf("/sys/dev/char/226:%d/device/%s", minor, file), context.temp_allocator)
		return strings.trim_space(string(data)) if err == nil else ""
	}
	minor := r.render_node[1]
	hint = read(minor, "vendor") == "0x10de" && read(minor, "boot_vga") == "0"
	if hint do log.info("hybrid GPU: launching clients with DRI_PRIME=1 so Mesa OpenGL renders on the other GPU")
	return hint
}

// ---------------------------------------------------------------------------- input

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
	case .ESCAPE:
		if shift do input.quit = true
		else do return false
	case:
		return false
	}
	return true
}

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
		// Super+Space opens the launcher and Alt+Space cycles the layout (dwindle, master,
		// floating), whichever key MOD is
		if k.down && k.scancode == .SPACE && k.mod & (sdl.KMOD_CTRL | sdl.KMOD_SHIFT) == {} {
			gui, alt := k.mod & sdl.KMOD_GUI != {}, k.mod & sdl.KMOD_ALT != {}
			if gui != alt {
				if gui do drawers_launcher_toggle()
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

// ---------------------------------------------------------------------------- quitting

// The running compositor's pid, in $XDG_RUNTIME_DIR/<socket>.weaver.pid, so
// `weaver --quit` (from a terminal inside it, or anywhere) can ask it to stop. As a
// login session, WC stopping ends the session and greetd shows the login screen again.
@(private = "file")
pidfile_path :: proc(socket: string) -> string {
	dir := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	if dir == "" do dir = "/tmp"
	return fmt.tprintf("%s/%s.weaver.pid", dir, socket)
}

@(private = "file")
write_pidfile :: proc() {
	if comp.socket == "" do return
	_ = os.write_entire_file(pidfile_path(comp.socket), transmute([]u8)fmt.tprintf("%d\n", posix.getpid()))
}

@(private = "file")
remove_pidfile :: proc() {
	if comp.socket != "" do os.remove(pidfile_path(comp.socket))
}

// `weaver --quit`: SIGTERM to the WC this terminal runs in ($WAYLAND_DISPLAY), else to
// every running one. Returns the exit status.
quit_running :: proc() -> int {
	dir := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	if dir == "" do dir = "/tmp"
	files := make([dynamic]string, context.temp_allocator)
	if wd := os.get_env("WAYLAND_DISPLAY", context.temp_allocator); wd != "" && os.exists(pidfile_path(wd)) {
		append(&files, pidfile_path(wd))
	} else if infos, err := os.read_directory_by_path(dir, -1, context.temp_allocator); err == nil {
		for fi in infos do if strings.has_suffix(fi.name, ".weaver.pid") do append(&files, fi.fullpath)
	}
	if len(files) == 0 {
		fmt.eprintln("weaver: no running Weaver Compositor found")
		return 1
	}
	for f in files {
		data, err := os.read_entire_file(f, context.temp_allocator)
		if err != nil do continue
		pid, ok := strconv.parse_int(strings.trim_space(string(data)))
		if !ok do continue
		if posix.kill(posix.pid_t(pid), .SIGTERM) == .OK do fmt.printfln("weaver: asked %d to quit", pid)
	}
	return 0
}

// What the platform layer (the seat, libinput) needs from above it (platform/hooks.odin).
platform_hooks :: proc() {
	platform.hooks = {
		event          = handle_event,
		screen_size    = proc() -> [2]f32 { return {f32(r.swap_extent.width), f32(r.swap_extent.height)} },
		key_repeat     = key_repeat,
		keymap         = proc() -> ^xkb.Keymap { return comp.seat.keymap },
		release_all    = seat_release_all,
		display_pause  = kms_pause,
		display_resume = kms_resume,
	}
}

// What the renderer does on the shell's behalf (render/hooks.odin).
render_hooks :: proc() {
	render.hooks = {
		scene_teardown = scene_shutdown,
		capture_record = screencopy_record,
		capture_finish = screencopy_finish,
		frame_captured = shot_captured,
	}
}

// What the compositor asks the shell (wayland/hooks.odin).
wayland_hooks :: proc() {
	wayland.hooks = {
		window_closing = scene_window_closing,
		desktop_rect   = window_desktop_rect,
		desktop_size   = window_desktop_size,
	}
}
