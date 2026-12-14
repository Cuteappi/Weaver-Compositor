// The apps WC starts: launching them as its clients (posix_spawn, the environment that keeps
// them on Wayland), collecting them when they exit, and noticing a launch that handed its
// window to a copy already running elsewhere.
package wc

import "wc:base"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"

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

	// Nested, the host's WAYLAND_DISPLAY is in our own environment and anything that
	// re-reads it (wrappers, `env` lines, login shells) would put the app on the host. So
	// the command names our socket itself as well.
	line := cmd
	if base.backend == .Nested do line = fmt.tprintf("export WAYLAND_DISPLAY=%s; unset DISPLAY WAYLAND_SOCKET; %s", comp.socket, own_instance(cmd))
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(line, context.temp_allocator), nil}
	pid: posix.pid_t
	if err := posix.posix_spawn(&pid, "/bin/sh", nil, nil, raw_data(argv), raw_data(env)); err != .NONE {
		log.errorf("failed to launch %q: %v", cmd, err)
		return
	}
	log.infof("launched %q on %s (pid %d)", cmd, comp.socket, pid)
	child_track(pid)
	label := name
	if label == "" {
		first, _, _ := strings.partition(strings.trim_space(cmd), " ")
		label = filepath.base(first)
	}
	append(&launches, Launch{pid = pid, name = strings.clone(label), at_ns = time_ns(), windows = comp.windows_opened})
}

// Browsers and editors run once per profile: launched again, they hand the request to the
// copy already running and exit, and that copy opens the window on its own display, the
// host's. Nested, when such an app already runs on the host, it is started with a
// profile of its own (kept under ~/.local/share/weaver/profiles, so it remembers logins
// from one WC session to the next) so this copy is a new one, on our display.
@(private = "file")
FIREFOX_LIKE := []string{"zen", "zen-bin", "zen-browser", "firefox", "firefox-esr", "firefox-developer-edition", "librewolf", "floorp", "waterfox", "thunderbird"}
@(private = "file")
CHROMIUM_LIKE := []string{"chromium", "google-chrome", "google-chrome-stable", "brave", "brave-browser", "vivaldi", "vivaldi-stable", "microsoft-edge", "microsoft-edge-stable", "code", "code-oss", "codium", "vscodium", "cursor", "obsidian", "discord", "slack", "spotify"}

own_instance :: proc(cmd: string) -> string {
	trimmed := strings.trim_space(cmd)
	first, _, rest := strings.partition(trimmed, " ")
	name := filepath.base(first)
	firefox := slice.contains(FIREFOX_LIKE, name)
	if !firefox && !slice.contains(CHROMIUM_LIKE, name) do return cmd
	if !running_elsewhere(first) do return cmd

	data := os.get_env("XDG_DATA_HOME", context.temp_allocator)
	if data == "" do data = fmt.tprintf("%s/.local/share", os.get_env("HOME", context.temp_allocator))
	dir := fmt.tprintf("%s/weaver/profiles/%s", data, name)
	os.make_directory_all(dir)
	log.infof("%s already runs on another display: starting a copy with its own profile (%s)", name, dir)
	flags := fmt.tprintf("--profile '%s' --no-remote", dir) if firefox else fmt.tprintf("--user-data-dir='%s'", dir)
	return fmt.tprintf("%s %s %s", first, flags, rest)
}

// Whether the program `cmd0` names runs as a client of some other display: its process
// (matched by executable path, or by name for launcher scripts) has a WAYLAND_DISPLAY
// that is not ours.
@(private = "file")
running_elsewhere :: proc(cmd0: string) -> bool {
	path := cmd0
	if !strings.contains(cmd0, "/") {
		for d in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
			p := fmt.tprintf("%s/%s", d, cmd0)
			if os.exists(p) { path = p; break }
		}
	}
	real := path
	if r := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator), nil); r != nil {
		real = strings.clone(string(r), context.temp_allocator)
		posix.free(r)
	}
	names := []string{filepath.base(cmd0), filepath.base(real)}

	procs, err := os.read_all_directory_by_path("/proc", context.temp_allocator)
	if err != nil do return false
	buf: [4096]u8
	for fi in procs {
		if fi.type != .Directory || len(fi.name) == 0 || fi.name[0] < '0' || fi.name[0] > '9' do continue
		n := posix.readlink(strings.clone_to_cstring(fmt.tprintf("/proc/%s/exe", fi.name), context.temp_allocator), raw_data(buf[:]), len(buf))
		if n <= 0 do continue
		exe := string(buf[:n])
		if exe != real && !slice.contains(names, filepath.base(exe)) do continue
		environ, e := os.read_entire_file_from_path(fmt.tprintf("/proc/%s/environ", fi.name), context.temp_allocator)
		if e != nil do continue
		for kv in strings.split(string(environ), "\x00", context.temp_allocator) {
			if strings.has_prefix(kv, "WAYLAND_DISPLAY=") {
				if kv[len("WAYLAND_DISPLAY="):] != comp.socket do return true
			}
		}
	}
	return false
}

// The display the launcher names: our socket when we run nested in another compositor
// (where launching on the wrong one is possible), nothing on the DRM backend.
spawn_display :: proc() -> string {
	return comp.socket if base.backend == .Nested else ""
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
