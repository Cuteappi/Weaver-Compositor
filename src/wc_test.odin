// Unit tests for the logic that is easy to get subtly wrong. Run with `odin run build_wc.odin -file -- test`
package wc

import "wc:platform"

import "core:math"
import "core:testing"
import sdl "vendor:sdl3"
import "packages:wl"

@(test)
test_docked_picture_inside_glass :: proc(t: ^testing.T) {
	// Docked, the desktop covers the screen's glass and lies on the output, and
	// the desktop maps onto it pixel for pixel (dot output pixels each), so windows drawn
	// flat line up with their 3D pictures. A strip of the TV's frame stays in view.
	theme_link() // the TV's shape comes from the theme
	for output in ([][2]i32{{1920, 1080}, {906, 1036}, {3440, 1440}}) {
		scene.output = output
		for aspect in ([]f32{1.6, 4.0 / 3, 1.15, 2}) {
			for effect in ([]Effect{.Screen, .CRT}) {
				s := Screen{height = 0.42, aspect = aspect, effect = effect, dot = 2}
				g := screen_size(&s)
				half := screen_view_half(&s)
				// the phosphor fills the glass and tucks under the bezel's lip
				ph := phosphor_size(&s)
				testing.expect(t, 2 * half.x <= ph.x + 1e-5 && 2 * half.y <= ph.y + 1e-5, "desktop larger than the phosphor")
				testing.expect(t, 2 * half.x >= g.x && 2 * half.y >= g.y, "desktop does not cover the glass")
				r := picture_rect(&s)
				d := screen_dot(&s)
				ds := desk_size(&s)
				testing.expect(t, r[2] == ds.x * d && r[3] == ds.y * d, "picture is not desk_size * dot")
				o := opening_rect(&s)
				testing.expect(t, o[0] >= -0.5 && o[1] >= -0.5 && o[0] + o[2] <= f32(output.x) + 0.5 && o[1] + o[3] <= f32(output.y) + 0.5, "the bezel's opening is off the output")
				testing.expect(t, r[0] <= o[0] + 0.5 && r[1] <= o[1] + 0.5 && r[0] + r[2] >= o[0] + o[2] - 0.5 && r[1] + r[3] >= o[1] + o[3] - 0.5, "the picture does not fill the opening")
				d_cam := dock_distance(&s)
				mpp := 2 * d_cam * math.tan(f32(FOV_Y) * 0.5) / f32(output.y)
				testing.expect(t, abs(screen_scale(&s) - mpp * d) < 1e-7, "desktop pixel scale does not match the view")
				if aspect < 1.7 {
					testing.expect(t, opening_rect(&s)[1] > 0.02 * f32(output.y), "no frame in view above the picture")
				}
			}
		}
	}
}

@(test)
test_layouts_tile_without_overlap :: proc(t: ^testing.T) {
	area := [4]f32{10, 60, 1900, 1010}
	for layout in ([]Layout_Kind{.Dwindle, .Master}) { // the tiled ones: floating windows may overlap
		for n in 1 ..= 5 {
			s := Screen{layout = layout, ratio = 0.55}
			defer delete(s.tiles)
			defer delete(s.dwindle)
			for k in 0 ..< n do append(&s.tiles, Tile{window = {u32(k), 1}}) // (dwindle keys its tree by window)
			layout_tiles(&s, area, TILE_GAP_IN)
			for a, i in s.tiles {
				r := a.rect
				testing.expect(t, r[0] >= area[0] - 0.01 && r[1] >= area[1] - 0.01 && r[0] + r[2] <= area[0] + area[2] + 0.01 && r[1] + r[3] <= area[1] + area[3] + 0.01, "tile outside the area")
				testing.expect(t, r[2] > 0 && r[3] > 0, "empty tile")
				for b, j in s.tiles {
					if j <= i do continue
					q := b.rect
					overlap := r[0] < q[0] + q[2] - 0.01 && q[0] < r[0] + r[2] - 0.01 && r[1] < q[1] + q[3] - 0.01 && q[1] < r[1] + r[3] - 0.01
					testing.expect(t, !overlap, "tiles overlap")
				}
			}
			if layout == .Master && n > 1 do testing.expectf(t, abs(s.tiles[0].rect[2] - (area[2] - TILE_GAP_IN) * 0.55) < 0.5, "master width %v", s.tiles[0].rect)
		}
	}
}

@(test)
test_positioner_bottom_left_menu :: proc(t: ^testing.T) {
	// A menu anchored to the bottom-left of a button, growing down and right.
	p := Positioner {
		size        = {200, 300},
		anchor_rect = {10, 20, 40, 30},
		anchor      = u32(wl.Xdg_Positioner_Anchor.Bottom_Left),
		gravity     = u32(wl.Xdg_Positioner_Gravity.Bottom_Right),
		offset      = {0, 2},
	}
	testing.expect_value(t, positioner_place(p), [2]i32{10, 52})
}

@(test)
test_positioner_centered :: proc(t: ^testing.T) {
	p := Positioner{size = {100, 50}, anchor_rect = {0, 0, 200, 100}}
	testing.expect_value(t, positioner_place(p), [2]i32{50, 25})
}

@(test)
test_region_add_subtract :: proc(t: ^testing.T) {
	r: Region
	defer delete(r.ops)
	append(&r.ops, Region_Op{{0, 0, 100, 100}, true}, Region_Op{{40, 40, 20, 20}, false})
	testing.expect(t, region_contains(&r, {10, 10}), "inside the added rect")
	testing.expect(t, !region_contains(&r, {50, 50}), "inside the subtracted hole")
	testing.expect(t, !region_contains(&r, {150, 10}), "outside everything")
}

@(test)
test_ray_plane_and_sphere :: proc(t: ^testing.T) {
	ray := Ray{{0, 0, 10}, {0, 0, -1}}
	d, ok := ray_plane(ray, {0, 0, 0}, {0, 0, 1})
	testing.expect(t, ok && abs(d - 10) < 1e-4, "ray/plane distance")
	d, ok = ray_sphere(ray, {0, 0, 0}, 2)
	testing.expect(t, ok && abs(d - 8) < 1e-4, "ray/sphere distance")
	_, ok = ray_sphere(Ray{{5, 0, 10}, {0, 0, -1}}, {0, 0, 0}, 2)
	testing.expect(t, !ok, "ray misses the sphere")
}

@(test)
test_popup_unconstrain :: proc(t: ^testing.T) {
	CA :: wl.Xdg_Positioner_Constraint_Adjustment
	screen := [4]i32{0, 0, 1000, 800}
	// a 200x100 menu hanging off a button at the right edge, opening to the bottom right
	p := Positioner{size = {200, 100}, anchor_rect = {950, 10, 40, 20}, anchor = 8, gravity = 8}
	pos, size := positioner_unconstrain(p, screen)
	testing.expect_value(t, pos, [2]i32{990, 30}) // no adjustment allowed: stays put
	// flip_x: opens to the left of the anchor instead (anchor/gravity bottom_left)
	p.adjustment = u32(CA.Flip_X)
	pos, size = positioner_unconstrain(p, screen)
	testing.expect_value(t, pos, [2]i32{750, 30})
	testing.expect_value(t, size, [2]i32{200, 100})
	// slide_x: pushed back inside the right edge
	p.adjustment = u32(CA.Slide_X)
	pos, _ = positioner_unconstrain(p, screen)
	testing.expect_value(t, pos, [2]i32{800, 30})
	// resize_y: a tall menu near the bottom is cut to what fits
	p = Positioner{size = {100, 400}, anchor_rect = {10, 600, 10, 10}, anchor = 2, gravity = 2, adjustment = u32(CA.Resize_Y)}
	pos, size = positioner_unconstrain(p, screen)
	testing.expect_value(t, pos.y, 610)
	testing.expect_value(t, size.y, 190)
	// flip_y that still does not fit falls through to slide_y
	p = Positioner{size = {100, 700}, anchor_rect = {10, 400, 10, 10}, anchor = 2, gravity = 2, adjustment = u32(CA.Flip_Y) | u32(CA.Slide_Y)}
	pos, _ = positioner_unconstrain(p, screen)
	testing.expect_value(t, pos.y, 100)
}

// The VT backend's input -> SDL events: libinput's motion, buttons and scrolling, and the
// keyboard's modifiers reaching the key events.
@(test)
test_drm_input_events :: proc(t: ^testing.T) {
	@(static) got: [dynamic]sdl.Event
	clear(&got)
	platform_hooks() // (main sets them up; the screen size comes through them)
	platform.input_drm_sink = proc(ev: ^sdl.Event) { append(&got, ev^) }
	defer platform.input_drm_sink = nil
	defer delete(got)
	r.swap_extent = {1920, 1080}
	input.mouse = {100, 100}

	input_motion({10, -4})
	testing.expect(t, len(got) == 1 && got[0].type == .MOUSE_MOTION && got[0].motion.x == 110 && got[0].motion.y == 96, "motion")
	input_motion({-500, 0}) // the pointer is clamped to the screen; xrel is the device's own movement (aiming uses it)
	testing.expect(t, len(got) == 2 && got[1].motion.x == 0 && got[1].motion.xrel == -500, "motion clamps to the output, xrel does not")
	input_button(0x111, true) // BTN_RIGHT
	testing.expect(t, len(got) == 3 && got[2].type == .MOUSE_BUTTON_DOWN && got[2].button.button == 3, "right button is SDL button 3")
	input_scroll({0, 1}) // libinput: one notch down
	testing.expect(t, len(got) == 4 && got[3].type == .MOUSE_WHEEL && got[3].wheel.y == -1, "scrolling down is SDL wheel -1")

	clear(&got)
	input_key(56, true) // KEY_LEFTALT
	input_key(28, true) // KEY_ENTER
	testing.expect(t, len(got) == 2 && got[1].key.scancode == .RETURN && got[1].key.mod & sdl.KMOD_ALT != {} && got[1].key.raw == 28, "Alt+Enter")
	input_key(28, false)
	input_key(56, false)
	testing.expect(t, input_drm.mods == {}, "modifiers released")
}
