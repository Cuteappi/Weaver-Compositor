// What the whole process shares, below every other layer: the input state, which display
// backend is running, the clock, the Odin context C callbacks run with, the child processes
// to collect, and where WC's data files are. Everything else in WC imports this; it imports
// nothing of WC's but core.
package base

import "wc:core"
import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import sdl "vendor:sdl3"

_ :: os

Vec2 :: core.Vec2

Input :: struct {
	mod:            sdl.Keymod,
	mod_name:       string,
	raw_offset:     u32,    // host raw keycode - evdev keycode (0 on Wayland, 8 on X11)
	mouse:          Vec2,
	mouse_moved:    bool,
	scripted:       bool, // --scripted-input: only --at actions drive the pointer and keys
	orbit_drag:     bool,
	consumed:       [512]bool, // scancodes whose press was a keybind (swallow the release)
	host_cursor:    bool,
	last_activity:  u64, // time of the last input event (idle throttling)
	host_shape:     sdl.SystemCursor, // the system cursor currently shown
	cursors:        [sdl.SystemCursor]^sdl.Cursor,
	quit:           bool,
	window:         ^sdl.Window, // the host window (nested backend; nil on a VT)
}

input: Input

Backend :: enum {
	Nested, // a window in another compositor (SDL3)
	Drm,    // the whole display, from a VT
}

backend: Backend

time_ns :: proc() -> u64 {
	return sdl.GetTicksNS()
}

// Children WC started and must collect (reap_children). Deck B's decoder thread adds to
// it too, hence the lock.
children: [dynamic]posix.pid_t

children_lock: sync.Mutex

child_track :: proc(pid: posix.pid_t) {
	if pid <= 0 do return
	sync.guard(&children_lock)
	append(&children, pid)
}

g_context: runtime.Context

// A path relative to the directory the binary is in (temp-allocated): the source tree
// (build/wc -> ../assets/...) or an install (/usr/bin/weaver -> ../share/weaver/...).
// The binary's real path, since argv[0] is just the name when it was found through PATH.
data_file :: proc(rel: string) -> string {
	context.allocator = context.temp_allocator
	exe_dir := filepath.dir(os.args[0])
	buf: [4096]u8
	if n, err := linux.readlink("/proc/self/exe", buf[:]); err == .NONE && n > 0 {
		exe_dir = filepath.dir(string(buf[:n]))
	}
	path, _ := filepath.join({exe_dir, rel}, context.temp_allocator)
	return path
}
