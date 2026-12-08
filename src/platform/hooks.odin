// The platform layer (the seat, libinput, DRM syncobjs) sits below the compositor, the
// renderer and the shell, so it never calls up into them. What it needs from above, the
// shell hands it here at startup (main.odin platform_hooks).
package platform

import "wc:base"
import "packages:bindings/xkb"
import sdl "vendor:sdl3"

Hooks :: struct {
	event:          proc(ev: ^sdl.Event),        // an input event, translated to SDL's form
	screen_size:    proc() -> [2]f32,            // the output, in pixels (absolute pointers, clamping)
	key_repeat:     proc() -> (rate, delay: i32), // what the compositor tells clients
	keymap:         proc() -> ^xkb.Keymap,       // the keyboard layout (keycodes -> characters)
	release_all:    proc(),                      // let go of every key and button (VT switch)
	display_pause:  proc(),                      // another VT took the display
	display_resume: proc(),                      // ...and gave it back
}

hooks: Hooks

// base's names, as this package uses them
input := &base.input
time_ns :: base.time_ns
Vec2 :: [2]f32
