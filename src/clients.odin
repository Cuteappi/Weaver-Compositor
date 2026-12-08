// The apps WC starts: launching them as its clients (posix_spawn, the environment that keeps
// them on Wayland), collecting them when they exit, and noticing a launch that handed its
// window to a copy already running elsewhere.
package wc

import "wc:base"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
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
