// The docked TV. Every workspace's desktop is drawn into its screen's texture and shown
// on its screen mesh in the scene (tiling.odin, mesh.slang tube_fx). Docked, the camera
// keeps the TV's frame in view around the screen, and in the booth its bulbs, clock,
// display and knobs (booth.odin, "the TV's controls") are the workspace's status bar and
// its controls: the pointer off the screen works them.
//
// The TV also has an on-screen display: green text in the picture's top right (the
// channel, the mode), drawn into the screen's texture, so it gets the tube's look too.
package wc

import "core:fmt"
import "core:math"

OSD_TIME  :: 2.6
OSD_GREEN :: [4]f32{0.35, 1.0, 0.42, 1}

MODE_NAMES := [?]string{"PLAIN", "CRT"}

// The TV's own green text in the top right of the picture: a dark outline, then the text,
// drawn into the docked screen's texture.
osd_draw :: proc(out: ^[dynamic]Draw, s: ^Screen) {
	t := scene.time - scene.osd_time
	if scene.osd_text == "" || t < 0 || t > OSD_TIME do return
	D := desk_size(s)
	a := clamp((OSD_TIME - t) / 0.4, 0, 1)
	d := screen_dot(s)
	px := max(math.round(30 * ui_scale() / d), 9)
	tt := ui_text_texture("tv.osd", &ui.font_mono_bold, scene.osd_text, px)
	if texture_get(tt.texture) == nil do return
	w, h := f32(tt.size.x), f32(tt.size.y)
	pad := f32(tt.pad)
	// the top right of what the bezel leaves in view (tiling.odin screen_text_area)
	area := screen_text_area(s)
	x := math.round(area[0] + area[2] - (w - 2 * pad)) - pad
	y := math.round(area[1]) - pad
	o := max(math.round(2 / d), 1)
	for off in ([][2]f32{{-o, 0}, {o, 0}, {0, -o}, {0, o}, {o, o}}) {
		append(out, Draw {
			mesh = &scene.quad, model = target_quad(D, x + off.x, y + off.y, w, h), clip_space = true,
			color = srgb({0, 0, 0, 0.85}), texture = tt.texture, effect = .UI_Text, opacity = a,
		})
	}
	append(out, Draw {
		mesh = &scene.quad, model = target_quad(D, x, y, w, h), clip_space = true,
		color = srgb(OSD_GREEN), texture = tt.texture, effect = .UI_Text, opacity = a,
	})
}

// ---------------------------------------------------------------------------- input

// Docked in the booth, is the pointer off the picture (on the TV's frame)? Then the
// control under it, if any, is hovered (booth.hover), and nothing else takes the pointer.
frame_hover_update :: proc(p: Vec2) -> bool {
	wi := docked_workspace()
	if wi < 0 do return false
	if on_picture(&scene.workspaces[wi].screen, p) do return false
	booth.hover = booth_pick_on_screen(camera_ray(p.x, p.y), wi)
	return true
}

// A click on the docked TV's frame. Returns true if the pointer is on the frame.
frame_click :: proc(p: Vec2) -> bool {
	if !frame_hover_update(p) do return false
	if booth.hover >= 0 do booth_click(booth.hover)
	return true
}

// MODE: plain <-> CRT.
screen_cycle_effect :: proc(s: ^Screen) {
	screen_set_effect(s, .Screen if s.effect == .CRT else .CRT)
	mode := 1 if s.effect == .CRT else 0
	osd_show(fmt.tprintf("MODE %s", MODE_NAMES[mode]))
}

// Switches a screen's MODE with the change animated: the scanlines and phosphor dots fade
// in or out while the tube degausses (the picture wobbles and swirls with colour, and the
// coil thunks and hums).
screen_set_effect :: proc(s: ^Screen, effect: Effect) {
	if s.effect == effect do return
	s.effect = effect
	screen_degauss(s)
}

@(private = "file")
degauss_sound_at: f32 = -1

screen_degauss :: proc(s: ^Screen) {
	s.degauss = 1
	// one thunk however many screens change at once (a script switching them all)
	if scene.time != degauss_sound_at {
		degauss_sound_at = scene.time
		sound_degauss()
	}
}

// DOT: the CRT's pixel size, 1x -> 2x -> 3x (the desktop is resized to match).
screen_cycle_dot :: proc(s: ^Screen) {
	screen_step_dot(s, 1, wrap = true)
}

// DOT up or down by `step` (MOD+. / MOD+, , the knob, its wheel), 1..MAX_DOT. The desktop
// is resized to match: a bigger dot means fewer, fatter pixels.
screen_step_dot :: proc(s: ^Screen, step: int, wrap := false) {
	if s.effect != .CRT {
		osd_show("DOT: CRT MODE ONLY")
		return
	}
	d := s.dot + step
	if wrap && d > MAX_DOT do d = 1
	if clamp(d, 1, MAX_DOT) != s.dot do screen_degauss(s)
	s.dot = clamp(d, 1, MAX_DOT)
	ds := desk_size(s)
	osd_show(fmt.tprintf("DOT %dX  %.0fx%.0f", s.dot, ds.x, ds.y))
}
