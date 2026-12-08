// The compositor sits below the shell (the scene, tiling), so it never calls up into it.
// The three things it asks the shell, the shell hands it here (main.odin wayland_hooks).
package wayland

import "wc:core"

Hooks :: struct {
	window_closing: proc(w: core.Window),                      // keep its last picture for the close animation
	desktop_rect:   proc(w: core.Window) -> ([4]f32, bool),     // where the shell shows it (popup placement)
	desktop_size:   proc(w: core.Window) -> (core.Vec2, bool),  // the desktop it lives on (fullscreen size)
}

hooks: Hooks
