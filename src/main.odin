// WC: a gamified 3D Wayland compositor.
//
// Two backends, and in both WC is itself a Wayland server that apps connect to:
//   * nested: a window inside another compositor (SDL3 + Vulkan), the default when
//     WAYLAND_DISPLAY or DISPLAY is set;
//   * drm: run from a text console (a VT), WC drives the display itself (libdrm,
//     kms.odin), reads the keyboard and mouse through libinput (input_drm.odin), and gets
//     the devices from the seat (libseat, session.odin). Ctrl+Alt+F<n> switches VTs;
//     MOD+M quits.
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
import "core:strconv"
import "core:strings"
import "core:sys/linux"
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
	cpu_sum: u64 // CPU work of the frames this second (WC_FPS)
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
		if quiet && camera_settled() && !tiling_dragging() && len(typed) == 0 && comp.drag == nil && !physics_active() && !gun_animating() && !screencopy_wanted() && !tiles_moving && now - last < idle_interval {
			wait_for_events(wl_fd, 4)
			free_all(context.temp_allocator)
			continue
		}
		dt := clamp(f32(now - last) / 1e9, 0, 0.1) * time_scale
		r.wait_ns = 0
		last = now

		scene_handle_window_events()
		script_update(dt)
		scene_update(dt)
		shot_update()
		physics_update(dt)
		editor_update()
		if !editor.active && !shot_selecting() && (input.mouse_moved || scene.camera.flying || comp.seat.repick) do pointer_update()
		input.mouse_moved, comp.seat.repick = false, false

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
			work := time_ns() - now - r.wait_ns
			perf_cpu(work) // the frame's own work, without its waits
			cpu_sum += work
		} else {
			// Nothing was shown (minimized, or the swapchain is being rebuilt): no frame
			// callbacks, so clients stop drawing too, and no spinning. Wait a little.
			wait_for_events(wl_fd, 16)
		}

		frames += 1
		if now - fps_mark >= 1_000_000_000 {
			if os.get_env("WC_FPS", context.temp_allocator) != "" do log.infof("%d fps, cpu %.2f ms (t=%.2f) cur=%d flying=%v eye=%v", frames, f64(cpu_sum) / 1e6 / f64(max(frames, 1)), elapsed, scene.current, scene.camera.flying, scene.camera.eye)
			frames, fps_mark, cpu_sum = 0, now, 0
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

// ---------------------------------------------------------------------------- input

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
		wait_dispatch  = comp_dispatch,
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
